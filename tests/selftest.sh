#!/bin/bash
#
# 워커 검증 로직 자체 검사 (네트워크·프린터 없이 실행)
# openssl 로 휴대폰 패스키(ES256)를 흉내 내서 정상 케이스와 공격 케이스를 확인합니다.
#   bash tests/selftest.sh
#
set -euo pipefail
export LC_ALL=C
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
T="$(mktemp -d "${TMPDIR:-/tmp}/rp-selftest.XXXXXX")"
trap 'rm -rf "$T"' EXIT

APP="$T/app"; OUT="$T/out"; REMOTE="$T/remote.git"; SRC="$T/src"
RP_ID="example.github.io"; ORIGIN="https://example.github.io"
mkdir -p "$APP" "$OUT"
for c in age age-keygen openssl git plutil xxd; do command -v "$c" >/dev/null || { echo "없음: $c"; exit 1; }; done

b64url() { base64 | tr -d '\n=' | tr '/+' '_-'; }

# 맥북 쪽
age-keygen -o "$APP/identity.txt" 2>/dev/null
RECIPIENT="$(age-keygen -y "$APP/identity.txt")"
printf 'RP_ID=%s\nORIGIN=%s\nDRY_RUN_DIR=%s\n' "$RP_ID" "$ORIGIN" "$OUT" >"$APP/config"
git init -q --bare -b main "$REMOTE"
git init -q -b main "$SRC"
git -C "$SRC" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
git -C "$SRC" push -q "$REMOTE" main
git clone -q --mirror "$REMOTE" "$APP/mailbox.git"

push() { git -C "$SRC" add -A && git -C "$SRC" -c user.name=t -c user.email=t@t commit -q -m "$1" && git -C "$SRC" push -q "$REMOTE" main; }
run() { RP_APP_DIR="$APP" bash "$ROOT/lib/rp-worker.sh"; }

# 휴대폰 패스키 흉내 (P-256)
new_device() { # $1=dir
  mkdir -p "$1"
  openssl ecparam -name prime256v1 -genkey -noout -out "$1/priv.pem" 2>/dev/null
  openssl pkey -in "$1/priv.pem" -pubout -outform DER | base64 | tr -d '\n' >"$1/spki"
  openssl rand 16 | b64url >"$1/cred"
}
new_device "$T/phone"; new_device "$T/stranger"

# 페어링: 맥북이 만든 코드, 휴대폰이 devices/<pairId>.json 업로드
PAIR="pair$(openssl rand -hex 4)"; SECRET="$(openssl rand -hex 32)"
printf '%s %s %s\n' "$PAIR" "$SECRET" "$(date +%s)" >"$APP/pairing"
CRED="$(cat "$T/phone/cred")"; SPKI="$(cat "$T/phone/spki")"
MAC="$(printf '%s' "$CRED.$SPKI" | openssl dgst -sha256 -hmac "$SECRET" | awk '{print $NF}')"
mkdir -p "$SRC/devices" "$SRC/queue"
# 공격자가 비밀값 없이 등록 시도 → 무시돼야 함
printf '{"credId":"%s","spki":"%s","mac":"%s"}' "$(cat "$T/stranger/cred")" "$(cat "$T/stranger/spki")" "deadbeef" >"$SRC/devices/$PAIR.json"
push "bad pair"; run
[ -z "$(ls "$APP/devices")" ] || { echo "FAIL: 잘못된 HMAC 로 기기가 등록됨"; exit 1; }
printf '{"credId":"%s","spki":"%s","mac":"%s"}' "$CRED" "$SPKI" "$MAC" >"$SRC/devices/$PAIR.json"
push "pair"; run
[ -f "$APP/devices/$CRED.pem" ] || { echo "FAIL: 페어링"; cat "$APP/logs/worker.log"; exit 1; }
[ ! -s "$APP/pairing" ] || { echo "FAIL: 페어링 코드가 소모되지 않음"; exit 1; }
echo "ok  페어링 (잘못된 HMAC 거부, 올바른 HMAC 등록, 코드 1회용)"

# 작업 만들기. 옵션: dev= flags= origin= created= tamper=
make_job() { # $1=job $2=평문파일, 이후 key=value
  local job="$1" plain="$2"; shift 2
  local dev="$T/phone" flags="05" origin="$ORIGIN" created="$(date +%s)000" tamper=""
  local kv; for kv in "$@"; do eval "${kv%%=*}=\"\${kv#*=}\""; done
  local d="$SRC/queue/$job" w="$T/w-$job"; mkdir -p "$d" "$w"
  age -r "$RECIPIENT" -o "$d/doc.age" "$plain"
  local sha; sha="$(shasum -a 256 "$d/doc.age" | awk '{print $1}')"
  printf '{"v":1,"job":"%s","created":%s,"sha256":"%s","size":%s}' "$job" "$created" "$sha" "$(wc -c <"$d/doc.age" | tr -d ' ')" >"$d/meta.json"
  local chal; chal="$(openssl dgst -sha256 -binary "$d/meta.json" | b64url)"
  printf '{"type":"webauthn.get","challenge":"%s","origin":"%s","crossOrigin":false}' "$chal" "$origin" >"$w/cd.json"
  { printf '%s' "$RP_ID" | openssl dgst -sha256 -binary; printf "\\x$flags\\x00\\x00\\x00\\x00"; } >"$w/ad.bin"
  { cat "$w/ad.bin"; openssl dgst -sha256 -binary "$w/cd.json"; } >"$w/signed.bin"
  openssl dgst -sha256 -sign "$dev/priv.pem" -out "$w/sig.der" "$w/signed.bin"
  printf '{"credId":"%s","authData":"%s","clientData":"%s","sig":"%s"}' \
    "$(cat "$dev/cred")" "$(b64url <"$w/ad.bin")" "$(b64url <"$w/cd.json")" "$(b64url <"$w/sig.der")" >"$d/assert.json"
  case "$tamper" in
    doc) age -r "$RECIPIENT" -o "$d/doc.age" "$T/evil.pdf" ;;   # 문서만 바꿔치기
    docmeta)                                                     # 문서 바꾸고 해시도 맞춤
      age -r "$RECIPIENT" -o "$d/doc.age" "$T/evil.pdf"
      sed -i '' "s/$sha/$(shasum -a 256 "$d/doc.age" | awk '{print $1}')/" "$d/meta.json" ;;
  esac
}

printf '%%PDF-1.4\n%% test\n' >"$T/ok.pdf"
printf '%%PDF-1.4\n%% evil\n' >"$T/evil.pdf"
printf 'just text\n' >"$T/plain.txt"
printf 'RPTXT1\n장보기: 우유\n' >"$T/ok.rptxt"
printf 'RPTXT1\n\xff\xfe bad\n' >"$T/bad.rptxt"
printf '\x89PNG\r\n\x1a\nxxxx' >"$T/ok.png"

make_job good-pdf "$T/ok.pdf"
make_job good-png "$T/ok.png"
make_job bad-stranger "$T/ok.pdf" dev="$T/stranger"
make_job bad-noUV "$T/ok.pdf" flags=01
make_job bad-origin "$T/ok.pdf" origin="https://evil.github.io"
make_job bad-old "$T/ok.pdf" created="$(( $(date +%s) - 8*86400 ))000"
make_job bad-doc "$T/ok.pdf" tamper=doc
make_job bad-docmeta "$T/ok.pdf" tamper=docmeta
make_job bad-type "$T/plain.txt"
make_job good-txt "$T/ok.rptxt"
make_job bad-txt "$T/bad.rptxt"
# 업로드 중(assert.json 없음) → 이번 주기엔 건드리지 않음
mkdir -p "$SRC/queue/partial"; cp "$SRC/queue/good-pdf/meta.json" "$SRC/queue/partial/"
push "jobs"; run

expect() { # $1=job $2=printed|rejected|none $3=이유
  local got; got="$(awk -v j="$1" '$1==j{print $3}' "$APP/state/done")"
  [ "${got:-none}" = "$2" ] || { echo "FAIL: $1 기대=$2 실제=${got:-none}"; cat "$APP/logs/worker.log"; exit 1; }
  if [ -n "${3:-}" ]; then grep -q "REJECT $1: $3" "$APP/logs/worker.log" || { echo "FAIL: $1 이유 '$3' 없음"; cat "$APP/logs/worker.log"; exit 1; }; fi
  echo "ok  $1 -> $2${3:+ ($3)}"
}
expect good-pdf printed
expect good-png printed
expect bad-stranger rejected "등록되지 않은 기기"
expect bad-noUV rejected "사용자 확인"
expect bad-origin rejected "origin 불일치"
expect bad-old rejected "너무 오래된 요청"
expect bad-doc rejected "문서 해시 불일치"
expect bad-docmeta rejected "challenge 불일치"
expect bad-type rejected "지원하지 않는 형식"
expect good-txt printed
expect bad-txt rejected "텍스트를 PDF"
expect partial none
cmp -s "$OUT/good-pdf.pdf" "$T/ok.pdf" || { echo "FAIL: 복호화 결과가 원본과 다름"; exit 1; }
echo "ok  복호화 결과 = 원본"

# 재전송: 다음 주기에 같은 작업을 다시 인쇄하지 않음
n="$(ls "$OUT" | wc -l)"; run
[ "$(ls "$OUT" | wc -l)" = "$n" ] && [ "$(grep -c '^good-pdf ' "$APP/state/done")" = 1 ] || { echo "FAIL: 재전송"; exit 1; }
echo "ok  재전송 차단 (같은 작업 다시 인쇄 안 함)"

# 시간당 한도
printf 'MAX_PER_HOUR=2\n' >>"$APP/config"
make_job over-limit "$T/ok.pdf"; push "limit"; run
expect over-limit none
grep -q "시간당 인쇄 한도" "$APP/logs/worker.log" && echo "ok  시간당 한도"

# ---------------------------------------------------------------------------
# AI 비서 자동 인쇄: ai/ 폴더에 올라온 파일 (AI_PRINT=1 일 때만)
# ---------------------------------------------------------------------------
printf 'MAX_PER_HOUR=100\n' >>"$APP/config"
mkdir -p "$SRC/ai"
printf '켜기 전 파일\n' >"$SRC/ai/before.txt"
push "ai before"; run
[ -z "$(grep '^ai-' "$APP/state/done")" ] || { echo "FAIL: 끈 상태에서 ai/ 인쇄"; exit 1; }
echo "ok  꺼져 있으면 ai/ 파일 인쇄 안 함"

printf 'AI_PRINT=1\n' >>"$APP/config"
printf '우유\n계란 한 판\n' >"$SRC/ai/장보기 목록.txt"
printf '# 아침 보고\n- 날씨 맑음\n' >"$SRC/ai/morning.md"
cp "$T/ok.pdf" "$SRC/ai/doc.pdf"
printf 'bin\000ary' >"$SRC/ai/bad.bin"
push "ai files"; run
ai_state() { awk -v j="ai-$(git -C "$SRC" rev-parse "HEAD:$1" | cut -c1-16)" '$1==j{print $3}' "$APP/state/done"; }
for f in "ai/장보기 목록.txt" ai/morning.md ai/doc.pdf ai/before.txt; do
  [ "$(ai_state "$f")" = printed ] || { echo "FAIL: $f 인쇄 안 됨"; cat "$APP/logs/worker.log"; exit 1; }
done
[ "$(ai_state ai/bad.bin)" = rejected ] || { echo "FAIL: 바이너리 거부"; exit 1; }
grep -q "AI 비서 파일: ai/장보기 목록.txt" "$APP/logs/worker.log" || { echo "FAIL: 한글·공백 파일 이름"; exit 1; }
echo "ok  켜면: 글(txt/md, 한글 이름)·PDF 인쇄, 바이너리 거부"

n="$(grep -c ' printed$' "$APP/state/done")"; run
[ "$(grep -c ' printed$' "$APP/state/done")" = "$n" ] || { echo "FAIL: ai/ 재인쇄"; exit 1; }
echo "ok  같은 파일은 한 번만 인쇄"

echo "ALL PASS"
