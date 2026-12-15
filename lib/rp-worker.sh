#!/bin/bash
#
# remote-print worker (macOS)
#
# launchd 가 60초마다 실행합니다. 하는 일:
#   1) 비공개 우편함 레포를 읽기 전용으로 fetch 합니다. (파일을 풀지도, 실행하지도 않습니다)
#   2) 새로 등록하려는 휴대폰이 있으면 페어링 비밀값으로 확인하고 등록합니다.
#   3) queue/<작업ID>/ 마다 패스키 서명을 검증하고, age 로 복호화하고, 형식을 확인한 뒤 인쇄합니다.
#
# 이 스크립트는 레포가 아니라 설치 폴더(~/Library/Application Support/remote-print)에서 실행됩니다.
# 우편함 레포에 무엇이 올라오든 여기서 실행되는 코드는 바뀌지 않습니다.
#
set -uo pipefail
umask 077
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export LC_ALL=C

APP="${RP_APP_DIR:-$HOME/Library/Application Support/remote-print}"
MIRROR="$APP/mailbox.git"
DEVICES="$APP/devices"
PAIRING="$APP/pairing"
LEDGER="$APP/state/done"
LOG="$APP/logs/worker.log"
LOCK="$APP/state/lock"
REF="refs/heads/main"

mkdir -p "$DEVICES" "$APP/state" "$APP/logs" || exit 1
touch "$LEDGER" "$PAIRING"

log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG"; }

# ---------------------------------------------------------------------------
# 설정: KEY=VALUE 만 읽습니다. 셸 코드로 실행(source)하지 않습니다.
# ---------------------------------------------------------------------------
PRINTER="" LP_OPTIONS="" RP_ID="" ORIGIN="" MAX_BYTES=20000000 MAX_PER_HOUR=20 MAX_AGE_DAYS=7 DRY_RUN_DIR=""
if [ -f "$APP/config" ]; then
  while IFS='=' read -r k v || [ -n "$k" ]; do
    case "$k" in
      PRINTER) PRINTER="$v" ;;
      LP_OPTIONS) LP_OPTIONS="$v" ;;
      RP_ID) RP_ID="$v" ;;
      ORIGIN) ORIGIN="$v" ;;
      MAX_BYTES) case "$v" in ''|*[!0-9]*) ;; *) MAX_BYTES="$v" ;; esac ;;
      MAX_PER_HOUR) case "$v" in ''|*[!0-9]*) ;; *) MAX_PER_HOUR="$v" ;; esac ;;
      MAX_AGE_DAYS) case "$v" in ''|*[!0-9]*) ;; *) MAX_AGE_DAYS="$v" ;; esac ;;
      DRY_RUN_DIR) DRY_RUN_DIR="$v" ;;  # 테스트용: 인쇄 대신 이 폴더로 복사
    esac
  done <"$APP/config"
fi
if [ -z "$RP_ID" ] || [ -z "$ORIGIN" ]; then
  log "ERROR config 에 RP_ID/ORIGIN 이 없습니다. install.sh 를 다시 실행하세요."
  exit 1
fi

# ---------------------------------------------------------------------------
# 중복 실행 방지
# ---------------------------------------------------------------------------
if ! mkdir "$LOCK" 2>/dev/null; then
  if [ -n "$(find "$LOCK" -maxdepth 0 -mmin +10 2>/dev/null)" ]; then
    rm -rf "$LOCK"; mkdir "$LOCK" 2>/dev/null || exit 0
  else
    exit 0
  fi
fi
WORK="$(mktemp -d "${TMPDIR:-/tmp}/remote-print.XXXXXX")" || exit 1
trap 'rm -rf "$LOCK" "$WORK"' EXIT
trap 'exit 1' INT TERM HUP  # 신호를 받으면 정리 후 바로 끝냄 (정리만 하고 계속 돌면 상태 파일을 망칠 수 있음)

# ---------------------------------------------------------------------------
# 도우미
# ---------------------------------------------------------------------------
b64url_decode() { # stdin: base64url 문자열 -> stdout: 바이트
  local s; s="$(tr -d '\n' | tr '_-' '/+')"
  case $(( ${#s} % 4 )) in 2) s="$s==" ;; 3) s="$s=" ;; esac
  printf '%s' "$s" | base64 -D 2>/dev/null
}
b64url_encode() { base64 | tr -d '\n=' | tr '/+' '_-'; }
sha256_hex() { shasum -a 256 "$1" | awk '{print $1}'; }
json_get() { plutil -extract "$2" raw -o - "$1" 2>/dev/null; }      # 파일 키
blob() { git --git-dir="$MIRROR" cat-file blob "$REF:$1" 2>/dev/null; }
valid_id() { case "$1" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac; [ "${#1}" -le 128 ]; }
now_ms() { printf '%s000\n' "$(date +%s)"; }

# ---------------------------------------------------------------------------
# 1) 읽기 전용 fetch (작업 트리 없음)
# ---------------------------------------------------------------------------
if [ ! -d "$MIRROR" ]; then
  log "ERROR 우편함 미러가 없습니다: $MIRROR"
  exit 1
fi
if ! git --git-dir="$MIRROR" fetch -q --prune origin "+$REF:$REF" >>"$LOG" 2>&1; then
  log "WARN fetch 실패 (네트워크/키 확인). 이전에 받은 내용으로 계속합니다."
fi
git --git-dir="$MIRROR" rev-parse -q --verify "$REF" >/dev/null || exit 0

# ---------------------------------------------------------------------------
# 2) 휴대폰 등록 (페어링)
#    pairing 파일 한 줄: <pairId> <secret> <만든시각epoch>
# ---------------------------------------------------------------------------
pair_devices() {
  local tmp="$WORK/pairing.new" now id secret ts f cred spki mac expect
  now="$(date +%s)"
  : >"$tmp"
  while read -r id secret ts; do
    [ -n "${id:-}" ] || continue
    valid_id "$id" || continue
    if [ $(( now - ${ts:-0} )) -gt 86400 ]; then
      log "페어링 코드가 만료되었습니다 (24시간): $id"
      continue
    fi
    f="$WORK/dev-$id.json"
    if ! blob "devices/$id.json" >"$f" || [ ! -s "$f" ]; then
      printf '%s %s %s\n' "$id" "$secret" "$ts" >>"$tmp"; continue
    fi
    cred="$(json_get "$f" credId)"; spki="$(json_get "$f" spki)"; mac="$(json_get "$f" mac)"
    expect="$(printf '%s' "$cred.$spki" | openssl dgst -sha256 -hmac "$secret" | awk '{print $NF}')"
    if ! valid_id "$cred" || [ -z "$spki" ] || [ "$mac" != "$expect" ]; then
      log "WARN 페어링 확인 실패 (비밀값 불일치): $id"
      printf '%s %s %s\n' "$id" "$secret" "$ts" >>"$tmp"; continue
    fi
    {
      echo "-----BEGIN PUBLIC KEY-----"
      printf '%s' "$spki" | fold -w 64
      echo
      echo "-----END PUBLIC KEY-----"
    } >"$WORK/dev.pem"
    if openssl pkey -pubin -in "$WORK/dev.pem" -noout 2>/dev/null; then
      mv "$WORK/dev.pem" "$DEVICES/$cred.pem"
      log "OK 새 휴대폰을 등록했습니다: ${cred:0:12}…"
    else
      log "WARN 페어링 공개키 형식이 잘못되었습니다: $id"
    fi
    # 성공했든 형식 오류든 이 코드는 다시 쓰지 않습니다.
  done <"$PAIRING"
  [ -f "$tmp" ] && mv "$tmp" "$PAIRING"
}
[ -s "$PAIRING" ] && pair_devices

# ---------------------------------------------------------------------------
# 3) 작업 검증
#    queue/<job>/meta.json   {"v":1,"job":"<job>","created":<ms>,"sha256":"<doc.age 해시>","size":<바이트>}
#    queue/<job>/doc.age     age 로 암호화된 문서
#    queue/<job>/assert.json {"credId","authData","clientData","sig"} (WebAuthn, base64url)
#    서명 challenge = SHA-256(meta.json 원본 바이트)
# ---------------------------------------------------------------------------
verify_job() { # $1=job $2=dir  -> 실패하면 이유를 출력하고 1
  local job="$1" d="$2" cred pem t chal want origin flags created now age_ms
  json_get "$d/meta.json" v | grep -qx 1 || { echo "meta 버전"; return 1; }
  [ "$(json_get "$d/meta.json" job)" = "$job" ] || { echo "meta 작업ID 불일치"; return 1; }
  [ "$(json_get "$d/meta.json" sha256)" = "$(sha256_hex "$d/doc.age")" ] || { echo "문서 해시 불일치"; return 1; }

  cred="$(json_get "$d/assert.json" credId)"
  valid_id "$cred" || { echo "credId 형식"; return 1; }
  pem="$DEVICES/$cred.pem"
  [ -f "$pem" ] || { echo "등록되지 않은 기기"; return 1; }

  json_get "$d/assert.json" authData | b64url_decode >"$d/authData.bin"
  json_get "$d/assert.json" clientData | b64url_decode >"$d/clientData.json"
  json_get "$d/assert.json" sig | b64url_decode >"$d/sig.der"
  [ -s "$d/authData.bin" ] && [ -s "$d/clientData.json" ] && [ -s "$d/sig.der" ] || { echo "서명 데이터 누락"; return 1; }

  t="$(json_get "$d/clientData.json" type)"
  [ "$t" = "webauthn.get" ] || { echo "clientData type"; return 1; }
  origin="$(json_get "$d/clientData.json" origin)"
  [ "$origin" = "$ORIGIN" ] || { echo "origin 불일치 ($origin)"; return 1; }
  chal="$(json_get "$d/clientData.json" challenge)"
  want="$(openssl dgst -sha256 -binary "$d/meta.json" | b64url_encode)"
  [ "$chal" = "$want" ] || { echo "challenge 불일치"; return 1; }

  # authenticatorData: rpIdHash(32) | flags(1) | counter(4) ...
  [ "$(head -c 32 "$d/authData.bin" | xxd -p -c 64)" = "$(printf '%s' "$RP_ID" | openssl dgst -sha256 -binary | xxd -p -c 64)" ] \
    || { echo "rpId 불일치"; return 1; }
  flags=$(( 16#$(xxd -s 32 -l 1 -p "$d/authData.bin") ))
  [ $(( flags & 1 )) -eq 1 ] && [ $(( flags & 4 )) -eq 4 ] || { echo "사용자 확인(Face ID) 없음"; return 1; }

  { cat "$d/authData.bin"; openssl dgst -sha256 -binary "$d/clientData.json"; } >"$d/signed.bin"
  openssl dgst -sha256 -verify "$pem" -signature "$d/sig.der" "$d/signed.bin" >/dev/null 2>&1 \
    || { echo "서명 검증 실패"; return 1; }

  created="$(json_get "$d/meta.json" created)"
  case "$created" in ''|*[!0-9]*) echo "created 형식"; return 1 ;; esac
  now="$(now_ms)"; age_ms=$(( now - created ))
  [ "$age_ms" -gt -600000 ] || { echo "미래 시각"; return 1; }
  [ "$age_ms" -lt $(( MAX_AGE_DAYS * 86400000 )) ] || { echo "너무 오래된 요청"; return 1; }
  return 0
}

detect_type() { # 매직 바이트로만 판단
  local h; h="$(head -c 8 "$1" | xxd -p)"
  case "$h" in
    255044462d*) echo pdf ;;          # %PDF-
    89504e470d0a1a0a) echo png ;;
    ffd8ff*) echo jpg ;;
    5250545854310a*) echo txt ;;      # "RPTXT1\n" + UTF-8 텍스트 (AI 비서가 보낸 글)
    *) echo "" ;;
  esac
}

printed_last_hour() {
  local since=$(( $(date +%s) - 3600 ))
  awk -v s="$since" '$3=="printed" && $2>=s' "$LEDGER" | wc -l | tr -d ' '
}

record() { printf '%s %s %s\n' "$1" "$(date +%s)" "$2" >>"$LEDGER"; }

# ---------------------------------------------------------------------------
# 4) 큐 처리
# ---------------------------------------------------------------------------
lp_args=()
[ -n "$PRINTER" ] && lp_args+=(-d "$PRINTER")
if [ -n "$LP_OPTIONS" ]; then
  read -r -a extra <<<"$LP_OPTIONS" || true
  lp_args+=(${extra[@]+"${extra[@]}"})
fi

# 복호화 → 형식 확인 → 인쇄. 0=인쇄함, 1=거부(기록함), 2=인쇄 실패(다음 주기에 다시)
print_doc() { # $1=job $2=dir (doc.age 있음)
  local job="$1" d="$2" kind ok
  if ! age -d -i "$APP/identity.txt" -o "$d/doc" "$d/doc.age" 2>>"$LOG"; then
    record "$job" rejected; log "REJECT $job: 복호화 실패"; return 1
  fi
  kind="$(detect_type "$d/doc")"
  if [ -z "$kind" ]; then
    record "$job" rejected; log "REJECT $job: 지원하지 않는 형식 (PDF/PNG/JPEG/텍스트만)"; return 1
  fi
  if [ "$kind" = txt ]; then  # 텍스트는 맥에서 직접 PDF 로 바꿔 인쇄
    tail -c +8 "$d/doc" >"$d/doc.txt"
    if ! iconv -f UTF-8 -t UTF-8 "$d/doc.txt" >/dev/null 2>&1 \
       || ! cupsfilter -i text/plain -m application/pdf "$d/doc.txt" >"$d/doc" 2>/dev/null \
       || [ "$(detect_type "$d/doc")" != pdf ]; then
      record "$job" rejected; log "REJECT $job: 텍스트를 PDF 로 바꾸지 못함"; return 1
    fi
    kind=pdf
  fi
  mv "$d/doc" "$d/doc.$kind"
  if [ -n "$DRY_RUN_DIR" ]; then
    cp "$d/doc.$kind" "$DRY_RUN_DIR/$job.$kind" && ok=1 || ok=0
  elif lp ${lp_args[@]+"${lp_args[@]}"} -t "remote-print" "$d/doc.$kind" >>"$LOG" 2>&1; then
    ok=1
  else
    ok=0
  fi
  if [ "$ok" = 1 ]; then
    record "$job" printed; log "OK 인쇄: $job ($kind)"; return 0
  fi
  log "ERROR 인쇄 실패, 다음 주기에 다시 시도: $job"; return 2
}

git --git-dir="$MIRROR" ls-tree --name-only "$REF" queue/ 2>/dev/null | while read -r path; do
  job="${path#queue/}"
  valid_id "$job" || continue
  grep -q "^$job " "$LEDGER" && continue

  if [ "$(printed_last_hour)" -ge "$MAX_PER_HOUR" ]; then
    log "WARN 시간당 인쇄 한도(${MAX_PER_HOUR}건)에 도달했습니다. 다음 주기에 이어서 합니다."
    break
  fi

  d="$WORK/$job"; mkdir -p "$d"
  blob "queue/$job/meta.json" >"$d/meta.json" && blob "queue/$job/assert.json" >"$d/assert.json" \
    && blob "queue/$job/doc.age" >"$d/doc.age" || { rm -rf "$d"; continue; }  # 아직 업로드 중
  [ -s "$d/assert.json" ] || { rm -rf "$d"; continue; }

  if [ "$(wc -c <"$d/doc.age" | tr -d ' ')" -gt "$MAX_BYTES" ]; then
    record "$job" rejected; log "REJECT $job: 크기 제한 초과"; rm -rf "$d"; continue
  fi
  if ! reason="$(verify_job "$job" "$d")"; then
    record "$job" rejected; log "REJECT $job: $reason"; rm -rf "$d"; continue
  fi
  print_doc "$job" "$d" || true
  rm -rf "$d"
done

# ---------------------------------------------------------------------------
# 5) AI 비서 자동 인쇄 (./install.sh --muse)
#    muse.txt                 AI 비서 서버의 비밀 주소 (https://.../p/<비밀값>)
#    muse-allow/meta.json     {"v":1,"job":"muse-allow","created","sha256":<muse.txt 해시>,...}
#    muse-allow/assert.json   휴대폰 Face ID 서명 (처음 켤 때 한 번)
#    서명이 지금의 muse.txt 를 가리킬 때만, 맥북이 그 서버에서 요청을 직접 가져와 인쇄합니다.
#    휴대폰에서 끄면(muse-allow 삭제) 바로 멈춥니다. 주소를 바꾸면 다시 켜야 합니다.
# ---------------------------------------------------------------------------
ALLOW_STATE="$APP/state/muse_allow"
muse_poll() {
  local d="$WORK/muse-allow" base sha reason since i job m doc_sha size
  mkdir -p "$d"
  if ! blob muse.txt >"$d/doc.age" || ! blob muse-allow/meta.json >"$d/meta.json" \
     || ! blob muse-allow/assert.json >"$d/assert.json"; then
    [ -f "$ALLOW_STATE" ] && { rm -f "$ALLOW_STATE"; log "OK AI 자동 인쇄를 껐습니다"; }
    return 0
  fi
  if [ "$(json_get "$d/meta.json" sha256)" != "$(sha256_hex "$d/doc.age")" ]; then  # 서버 주소가 바뀜
    [ -f "$ALLOW_STATE" ] && { rm -f "$ALLOW_STATE"; log "WARN AI 비서 서버 주소가 바뀌어 자동 인쇄를 멈췄습니다. 휴대폰에서 다시 켜세요."; }
    return 0
  fi
  sha="$(sha256_hex "$d/meta.json")"
  if [ "$(cat "$ALLOW_STATE" 2>/dev/null)" != "$sha" ]; then
    if ! reason="$(verify_job muse-allow "$d")"; then
      rm -f "$ALLOW_STATE"; log "REJECT AI 자동 인쇄 승인: $reason"; return 0
    fi
    echo "$sha" >"$ALLOW_STATE"; log "OK AI 자동 인쇄를 켰습니다 (휴대폰 Face ID 승인)"
  fi
  since=$(( $(json_get "$d/meta.json" created) - 600000 ))  # 켜기 10분 전 요청까지 (보내 놓고 켜는 경우)
  base="$(tr -d '\r\n' <"$d/doc.age")"
  case "$base" in
    https://*/p/*) ;;
    http://127.0.0.1:*/p/*) [ -n "$DRY_RUN_DIR" ] || return 0 ;;   # 자체 검사용
    *) log "WARN muse.txt 형식"; return 0 ;;
  esac

  curl -fsS --max-time 20 "$base/list" -o "$WORK/muse-list.json" 2>>"$LOG" || { log "WARN AI 비서 서버에 연결하지 못함"; return 0; }
  for i in $(seq 0 49); do
    job="$(plutil -extract "$i.job" raw -o - "$WORK/muse-list.json" 2>/dev/null)" || break
    valid_id "$job" || continue
    grep -q "^$job " "$LEDGER" && continue
    if [ "$(printed_last_hour)" -ge "$MAX_PER_HOUR" ]; then
      log "WARN 시간당 인쇄 한도(${MAX_PER_HOUR}건)에 도달했습니다. 다음 주기에 이어서 합니다."; break
    fi
    m="$WORK/m-$job"; mkdir -p "$m"
    plutil -extract "$i.meta" raw -o - "$WORK/muse-list.json" >"$m/meta.json" 2>/dev/null || continue
    [ "$(json_get "$m/meta.json" job)" = "$job" ] || continue
    case "$(json_get "$m/meta.json" created)" in ''|*[!0-9]*) continue ;; esac
    [ "$(json_get "$m/meta.json" created)" -ge "$since" ] || continue   # 그보다 오래된 요청은 인쇄하지 않음
    doc_sha="$(json_get "$m/meta.json" sha256)"
    curl -fsS --max-time 60 --max-filesize "$MAX_BYTES" "$base/doc/$job" -o "$m/doc.age" 2>>"$LOG" || continue
    size="$(wc -c <"$m/doc.age" | tr -d ' ')"
    if [ "$size" -gt "$MAX_BYTES" ] || [ "$(sha256_hex "$m/doc.age")" != "$doc_sha" ]; then
      record "$job" rejected; log "REJECT $job: AI 요청 문서 확인 실패"
    else
      print_doc "$job" "$m" && log "  ↳ AI 비서 요청: $(json_get "$m/meta.json" title)" || true
    fi
    grep -q "^$job " "$LEDGER" && curl -fsS --max-time 20 -X DELETE "$base/job/$job" >/dev/null 2>&1 || true
    rm -rf "$m"
  done
}
muse_poll

exit 0
