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
  local dev="$T/phone" flags="05" origin="$ORIGIN" created="$(date +%s)000" tamper="" raw=""
  local kv; for kv in "$@"; do eval "${kv%%=*}=\"\${kv#*=}\""; done
  local d="$SRC/queue/$job" w="$T/w-$job"; mkdir -p "$d" "$w"
  if [ -n "$raw" ]; then cp "$plain" "$d/doc.age"; else age -r "$RECIPIENT" -o "$d/doc.age" "$plain"; fi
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
# AI 비서 자동 인쇄: 휴대폰이 한 번 켜면 맥북이 서버에서 직접 가져와 인쇄
# ---------------------------------------------------------------------------
printf 'MAX_PER_HOUR=100\n' >>"$APP/config"
SRV="$T/srv"; mkdir -p "$SRV"; PORT=$(( 20000 + RANDOM % 20000 ))
cat >"$T/srv.py" <<'PY'
import http.server, json, os, sys
D, S = sys.argv[1], sys.argv[3]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def route(self):
        p = self.path.split("/")  # ['', 'p', S, what, job]
        return (p[3:] if len(p) > 3 and p[1] == "p" and p[2] == S else None)
    def do_GET(self):
        r = self.route()
        if r == ["list"]:
            out = [{"job": f[:-5], "meta": open(os.path.join(D, f)).read()} for f in sorted(os.listdir(D)) if f.endswith(".meta")]
            b = json.dumps(out).encode(); self.send_response(200); self.end_headers(); self.wfile.write(b)
        elif r and r[0] == "doc" and os.path.exists(os.path.join(D, r[1] + ".age")):
            b = open(os.path.join(D, r[1] + ".age"), "rb").read(); self.send_response(200); self.end_headers(); self.wfile.write(b)
        else: self.send_response(404); self.end_headers()
    def do_DELETE(self):
        r = self.route()
        if r and r[0] == "job":
            for e in (".meta", ".age"):
                try: os.remove(os.path.join(D, r[1] + e))
                except FileNotFoundError: pass
        self.send_response(204); self.end_headers()
http.server.HTTPServer(("127.0.0.1", int(sys.argv[2])), H).serve_forever()
PY
MS="musesecret123"
python3 -I "$T/srv.py" "$SRV" "$PORT" "$MS" & SRV_PID=$!
trap 'kill $SRV_PID 2>/dev/null; rm -rf "$T"' EXIT
sleep 1

ai_job() { # $1=job $2=평문 $3=created(ms) [$4=doc: 해시를 맞춘 뒤 문서만 바꿔치기]
  age -r "$RECIPIENT" -o "$SRV/$1.age" "$2"
  local sha; sha="$(shasum -a 256 "$SRV/$1.age" | awk '{print $1}')"
  [ "${4:-}" = doc ] && age -r "$RECIPIENT" -o "$SRV/$1.age" "$T/evil.pdf"
  printf '{"v":1,"job":"%s","created":%s,"sha256":"%s","size":1,"src":"Muse","title":"t"}' "$1" "$3" "$sha" >"$SRV/$1.meta"
}
allow() { # 휴대폰이 Face ID 로 "자동 인쇄 켜기" 서명. $@ = make_job 옵션 (dev= 등)
  rm -rf "$SRC/muse-allow"
  make_job muse-allow "$SRC/muse.txt" raw=1 "$@"
  mv "$SRC/queue/muse-allow" "$SRC/muse-allow"
}
printf 'http://127.0.0.1:%s/p/%s\n' "$PORT" "$MS" >"$SRC/muse.txt"
ai_job ai-before "$T/ok.rptxt" "$(( $(date +%s) - 1200 ))000"   # 켜기 20분 전
ai_job ai-justbefore "$T/ok.rptxt" "$(( $(date +%s) - 120 ))000"  # 켜기 2분 전
push "muse.txt"; run
expect ai-before none
[ ! -f "$APP/state/muse_allow" ] || { echo "FAIL: 켜기 전 상태"; exit 1; }; echo "ok  켜기 전: AI 요청 인쇄 안 함"

allow dev="$T/stranger"; push "allow by stranger"; run
expect ai-before none
grep -q "REJECT AI 자동 인쇄 승인: 등록되지 않은 기기" "$APP/logs/worker.log" || { echo "FAIL: 모르는 기기 승인"; exit 1; }; echo "ok  모르는 기기의 켜기 승인 거부"

allow; push "allow"
ai_job ai-good "$T/ok.rptxt" "$(( $(date +%s) + 5 ))000"
ai_job ai-bad "$T/ok.pdf" "$(( $(date +%s) + 5 ))000" doc
run
grep -q "OK AI 자동 인쇄를 켰습니다" "$APP/logs/worker.log" || { echo "FAIL: 켜기"; cat "$APP/logs/worker.log"; exit 1; }
expect ai-good printed
expect ai-justbefore printed
expect ai-bad rejected "AI 요청 문서 확인 실패"
expect ai-before none
[ ! -e "$SRV/ai-good.meta" ] && [ ! -e "$SRV/ai-bad.meta" ] && [ -e "$SRV/ai-before.meta" ] || { echo "FAIL: 서버 정리"; exit 1; }
echo "ok  켠 뒤: 승인 없이 바로 인쇄, 바꿔친 문서 거부, 켜기 10분 전 요청까지만 인쇄, 처리한 요청은 서버에서 삭제"

printf 'http://127.0.0.1:%s/p/%s\n' "$PORT" "othersecret" >"$SRC/muse.txt"; push "address changed"
ai_job ai-newaddr "$T/ok.rptxt" "$(( $(date +%s) + 5 ))000"; run
expect ai-newaddr none
grep -q "주소가 바뀌어 자동 인쇄를 멈췄습니다" "$APP/logs/worker.log" || { echo "FAIL: 주소 변경"; exit 1; }
echo "ok  서버 주소가 바뀌면 멈추고 다시 켜야 함"

printf 'http://127.0.0.1:%s/p/%s\n' "$PORT" "$MS" >"$SRC/muse.txt"; allow; push "allow again"
rm -f "$SRV"/*; run; [ -f "$APP/state/muse_allow" ] || { echo "FAIL: 다시 켜기"; exit 1; }
rm -rf "$SRC/muse-allow"; push "off"
ai_job ai-off "$T/ok.rptxt" "$(( $(date +%s) + 5 ))000"; run
expect ai-off none
grep -q "OK AI 자동 인쇄를 껐습니다" "$APP/logs/worker.log" || { echo "FAIL: 끄기"; exit 1; }
echo "ok  끄면 바로 멈춤"

echo "ALL PASS"
