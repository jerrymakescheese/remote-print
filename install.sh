#!/bin/bash
#
# remote-print 설치 (macOS)
#
#   ./install.sh          처음 설치 / 설정 다시 하기
#   ./install.sh --pair   휴대폰 한 대 더 연결 (새 QR 만 만듭니다)
#   ./install.sh --muse   AI 비서(Meta Muse 등) 연결용 MCP 서버를 Cloudflare Workers(무료)에 배포
#
# 하는 일
#   1) 필요한 도구 확인 (git, gh, age, qrencode)
#   2) 프린터 고르기 · 없으면 네트워크에서 찾아 등록 · 용지/양면 설정
#   3) 맥북 전용 암호화 키(age) 만들기
#   4) GitHub 에 비공개 우편함 레포 + 공개 휴대폰 페이지 레포 만들기 (둘 다 무료)
#   5) 우편함 읽기 전용 키 등록 · 백그라운드 작업(launchd) 등록
#   6) 휴대폰으로 찍을 QR 보여주기
#
set -euo pipefail
umask 077
export LC_ALL=en_US.UTF-8

SRC_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
APP="$HOME/Library/Application Support/remote-print"
LABEL="com.remote-print.worker"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
KEY="$APP/mailbox_ed25519"

say()  { printf '\n\033[1m%s\033[0m\n' "$*"; }
info() { printf '  %s\n' "$*"; }
die()  { printf '\n오류: %s\n' "$*" >&2; exit 1; }
ask()  { # $1=질문 $2=기본값 -> 답
  local a=""
  { printf '%s ' "$1" >/dev/tty && IFS= read -r a </dev/tty; } 2>/dev/null || true  # 터미널이 없으면 기본값
  printf '%s\n' "${a:-$2}"
}
yes_no() { case "$(ask "$1 [y/N]" n)" in y|Y|yes|YES|예|네|응) return 0 ;; *) return 1 ;; esac; }
conf_get() { [ -f "$APP/config" ] && sed -n "s/^$1=//p" "$APP/config" | tail -1 || true; }

[ "$(uname -s)" = "Darwin" ] || die "macOS 전용입니다."
mkdir -p "$APP" "$APP/devices" "$APP/state" "$APP/logs"
chmod 700 "$APP"

# ---------------------------------------------------------------------------
# 1) 도구
# ---------------------------------------------------------------------------
need=()
for c in git gh age qrencode; do command -v "$c" >/dev/null 2>&1 || need+=("$c"); done
if [ "${#need[@]}" -gt 0 ]; then
  command -v brew >/dev/null 2>&1 || die "다음 도구가 필요합니다: ${need[*]}  (Homebrew: https://brew.sh)"
  say "필요한 도구를 설치합니다: ${need[*]}"
  brew install "${need[@]}"
fi
if ! gh auth status >/dev/null 2>&1; then
  say "GitHub 로그인이 필요합니다."
  gh auth login -h github.com -p https -w
fi
OWNER="$(gh api user -q .login)" || die "GitHub 계정을 확인하지 못했습니다."

# ---------------------------------------------------------------------------
# 휴대폰 연결용 QR
# ---------------------------------------------------------------------------
show_pair_qr() {
  local repo page rh pair secret payload url
  repo="$(conf_get MAILBOX)"; page="$(conf_get PAGE_URL)"
  [ -n "$repo" ] && [ -n "$page" ] || die "먼저 ./install.sh 로 설치하세요."
  rh="$(age-keygen -y "$APP/identity.txt" | tr -d '\n' | shasum -a 256 | awk '{print $1}')"
  pair="p$(openssl rand -hex 8)"; secret="$(openssl rand -hex 32)"
  printf '%s %s %s\n' "$pair" "$secret" "$(date +%s)" >>"$APP/pairing"
  payload="$(printf '{"v":1,"repo":"%s","rh":"%s","pair":"%s","secret":"%s"}' "$repo" "$rh" "$pair" "$secret" | base64 | tr -d '\n=' | tr '/+' '_-')"
  url="${page}#s=${payload}"
  say "휴대폰 카메라로 이 QR 을 찍으세요 (24시간 동안 한 번만 쓸 수 있습니다)"
  qrencode -t ANSIUTF8 -m 2 "$url"
  info "QR 이 안 읽히면 이 주소를 휴대폰 Safari/Chrome 에 붙여 넣으세요:"
  info "$url"
  info ""
  info "이 QR 은 휴대폰 등록용 일회성 비밀값을 담고 있습니다. 다른 사람에게 보여주지 마세요."
  info "휴대폰에서: 토큰 넣기 → Face ID 로 등록 → 1분 뒤부터 인쇄할 수 있습니다."
}

if [ "${1:-}" = "--pair" ]; then
  show_pair_qr
  exit 0
fi

# ---------------------------------------------------------------------------
# AI 비서 연결 (MCP 서버, Cloudflare Workers 무료 요금제)
#   서버는 암호화된 "승인 대기" 요청만 우편함에 넣을 수 있습니다. 인쇄는 휴대폰 Face ID 승인 후에만 됩니다.
# ---------------------------------------------------------------------------
conf_set() { # $1=KEY $2=VALUE
  { grep -v "^$1=" "$APP/config" || true; printf '%s=%s\n' "$1" "$2"; } >"$APP/config.new" && mv "$APP/config.new" "$APP/config"
}

muse_setup() {
  local repo page W kv out url secret acct accts sha
  repo="$(conf_get MAILBOX)"; page="$(conf_get PAGE_URL)"
  [ -n "$repo" ] && [ -n "$page" ] || die "먼저 ./install.sh 로 설치하세요."
  command -v npm >/dev/null || die "Node.js 가 필요합니다: brew install node"
  W="$APP/muse"
  mkdir -p "$W"; rm -rf "$W/src"
  cp -R "$SRC_DIR/muse/src" "$SRC_DIR/muse/package.json" "$SRC_DIR/muse/package-lock.json" "$W/"
  say "1/3 준비 · Cloudflare 로그인 (무료 계정)"
  (cd "$W" && npm ci --no-audit --no-fund --silent) || die "npm install 실패"
  wr() { (cd "$W" && WRANGLER_HIDE_BANNER=true npx wrangler "$@"); }
  if ! wr whoami 2>&1 | grep -q "You are logged in"; then
    info "브라우저에서 Cloudflare 로그인(또는 무료 가입) 후 허용을 누르세요."
    wr login || die "Cloudflare 로그인 실패"
  fi
  acct="$(conf_get MUSE_ACCOUNT)"
  if [ -z "$acct" ]; then  # 계정이 여러 개면 첫 번째. 바꾸려면 MUSE_ACCOUNT=<id> ./install.sh --muse
    accts="$(wr whoami 2>&1 | awk -F'│' 'match($3,/[0-9a-f][0-9a-f]*/) && RLENGTH==32 {n=$2; gsub(/^ +| +$/,"",n); print substr($3,RSTART,32), n}')"
    acct="${MUSE_ACCOUNT:-$(printf '%s\n' "$accts" | awk 'NR==1{print $1}')}"
    [ -n "$acct" ] || die "Cloudflare 계정을 찾지 못했습니다."
    info "Cloudflare 계정: $(printf '%s\n' "$accts" | awk -v a="$acct" '$1==a{ $1=""; print }')"
    conf_set MUSE_ACCOUNT "$acct"
  fi
  export CLOUDFLARE_ACCOUNT_ID="$acct"
  kv="$(conf_get MUSE_KV)"
  if [ -z "$kv" ]; then
    out="$(wr kv namespace create remote-print-muse 2>&1)" || die "KV 만들기 실패: $out"
    kv="$(printf '%s' "$out" | grep -oE '[0-9a-f]{32}' | head -1)"
    [ -n "$kv" ] || die "KV id 를 찾지 못했습니다: $out"
    conf_set MUSE_KV "$kv"
  fi
  cat >"$W/wrangler.jsonc" <<JSON
{
  "name": "remote-print-muse",
  "main": "src/index.js",
  "compatibility_date": "2025-09-01",
  "compatibility_flags": ["global_fetch_strictly_public"],
  "workers_dev": true,
  "kv_namespaces": [{ "binding": "OAUTH_KV", "id": "$kv" }],
  "vars": {
    "PAGE_URL": "$page",
    "RECIPIENT": "$(age-keygen -y "$APP/identity.txt" | tr -d '\n')"
  }
}
JSON

  say "2/3 배포"
  [ -s "$APP/muse_secret" ] || openssl rand -hex 24 >"$APP/muse_secret"
  secret="$(cat "$APP/muse_secret")"
  out="$(wr deploy 2>&1)" || die "배포 실패: $out"
  url="$(printf '%s' "$out" | grep -oE 'https://[A-Za-z0-9.-]+\.workers\.dev' | head -1)"
  [ -n "$url" ] || die "배포 주소를 찾지 못했습니다: $out"
  printf '%s' "$secret" | wr secret put SECRET >/dev/null || die "비밀값 저장 실패"
  conf_set MUSE_URL "$url"

  say "3/3 휴대폰 페이지에 서버 알려 주기 (비공개 우편함의 muse.txt)"
  sha="$(gh api "repos/$repo/contents/muse.txt" -q .sha 2>/dev/null || true)"
  gh api -X PUT "repos/$repo/contents/muse.txt" -f message="remote-print: muse server" \
    -f content="$(printf '%s/p/%s\n' "$url" "$secret" | base64)" ${sha:+-f sha="$sha"} >/dev/null \
    || die "우편함에 muse.txt 를 쓰지 못했습니다."

  say "완료. Muse 에 이 주소 하나만 넣으세요"
  info "Muse → 설정 → Connectors(커넥터) → 사용자 지정 커넥터 추가 → 서버 주소:"
  info ""
  info "  $url/mcp/$secret"
  info ""
  info "API 키를 따로 묻는 화면이면:  서버 주소 $url/mcp  ·  API 키 $secret"
  info ""
  info "마지막으로 휴대폰 페이지의 \"AI 비서 자동 인쇄\"를 Face ID 로 한 번 켜세요. 그다음부터는 바로 인쇄됩니다."
  info "이 주소(API 키)가 열쇠입니다. 켜 두는 동안 이걸 아는 쪽은 인쇄할 수 있으니 다른 사람에게 보여주지 마세요."
  info "새면: rm \"$APP/muse_secret\" && ./install.sh --muse  (새 주소, 휴대폰에서 다시 켜기)"
}

if [ "${1:-}" = "--muse" ]; then
  muse_setup
  exit 0
fi

# ---------------------------------------------------------------------------
# 2) 프린터
# ---------------------------------------------------------------------------
say "1/5 프린터"
printers=()
while IFS= read -r p; do [ -n "$p" ] && printers+=("$p"); done < <(lpstat -e 2>/dev/null || true)
current="$(conf_get PRINTER)"
i=1
for p in ${printers[@]+"${printers[@]}"}; do
  mark=""; [ "$p" = "$current" ] && mark="  (현재 설정)"
  info "$i) $p$mark"; i=$((i + 1))
done
info "n) 네트워크에서 새 프린터 찾기"
default=""
[ -n "$current" ] && default="$current"
choice="$(ask "사용할 프린터 번호${default:+ (Enter = $default)}:" "")"

PRINTER=""
case "$choice" in
  "") PRINTER="$default" ;;
  n|N)
    info "네트워크에서 찾는 중 (최대 15초)…"
    uris=()
    while IFS= read -r line; do
      case "$line" in network\ dnssd://*|direct\ usb://*) uris+=("${line#* }") ;; esac
    done < <(lpinfo --timeout 15 --include-schemes dnssd,usb -v 2>/dev/null || true)
    [ "${#uris[@]}" -gt 0 ] || die "찾은 프린터가 없습니다. 프린터 전원과 같은 Wi-Fi 인지 확인하세요."
    i=1
    for u in "${uris[@]}"; do
      name="${u#*://}"; name="${name%%._*}"; name="${name%%\?*}"
      info "$i) $(printf '%b' "${name//%/\\x}")"; i=$((i + 1))
    done
    k="$(ask "등록할 프린터 번호:" "")"
    case "$k" in ''|*[!0-9]*) die "번호를 입력하세요." ;; esac
    [ "$k" -ge 1 ] && [ "$k" -le "${#uris[@]}" ] || die "없는 번호입니다."
    uri="${uris[$((k - 1))]}"
    name="${uri#*://}"; name="${name%%._*}"; name="${name%%\?*}"
    queue="$(printf '%b' "${name//%/\\x}" | tr -c 'A-Za-z0-9_-' '_' | sed 's/_*$//')"
    info "등록: $queue (드라이버 없이 AirPrint/IPP Everywhere 로)"
    lpadmin -p "$queue" -E -v "$uri" -m everywhere \
      || die "자동 등록에 실패했습니다. 시스템 설정 → 프린터 및 스캐너에서 추가한 뒤 다시 실행하세요."
    PRINTER="$queue"
    ;;
  *[!0-9]*) die "번호를 입력하세요." ;;
  *)
    [ "$choice" -ge 1 ] && [ "$choice" -le "${#printers[@]}" ] || die "없는 번호입니다."
    PRINTER="${printers[$((choice - 1))]}"
    ;;
esac
[ -n "$PRINTER" ] || die "프린터를 고르지 않았습니다."
info "프린터: $PRINTER"

# 이 프린터가 지원하는 옵션만 묻습니다.
opts="$(lpoptions -p "$PRINTER" -l 2>/dev/null || true)"
sizes="$(printf '%s\n' "$opts" | sed -n 's/^PageSize\/[^:]*: //p')"
LP_OPTIONS="-o fit-to-page"
if [ -n "$sizes" ]; then
  def_size="$(printf '%s\n' "$sizes" | tr ' ' '\n' | sed -n 's/^\*//p' | head -1)"
  common="$(printf '%s\n' "$sizes" | tr ' ' '\n' | tr -d '*' | grep -E '^(A4|A5|B5|Letter|Legal)$' | tr '\n' ' ' | sed 's/ $//')"
  size="$(ask "용지 크기 [${common:-$sizes}] (Enter = ${def_size:-기본값}):" "$def_size")"
  if [ -n "$size" ] && printf '%s\n' "$sizes" | tr ' ' '\n' | tr -d '*' | grep -qx -- "$size"; then
    LP_OPTIONS="-o media=$size $LP_OPTIONS"
  else
    info "지원 목록에 없는 크기라 프린터 기본값을 씁니다."
  fi
fi
if printf '%s\n' "$opts" | grep -qE '^Duplex/.*DuplexNoTumble'; then
  yes_no "양면으로 인쇄할까요?" && LP_OPTIONS="$LP_OPTIONS -o sides=two-sided-long-edge"
else
  info "이 프린터는 자동 양면 인쇄를 지원하지 않습니다."
fi
info "인쇄 옵션: $LP_OPTIONS"
if yes_no "지금 테스트 페이지를 인쇄해 볼까요?"; then
  printf 'remote-print 테스트 페이지\n\n프린터: %s\n옵션: %s\n%s\n' "$PRINTER" "$LP_OPTIONS" "$(date)" \
    | lp -d "$PRINTER" -t "remote-print test" >/dev/null && info "테스트 페이지를 보냈습니다."
fi

# ---------------------------------------------------------------------------
# 3) 맥북 암호화 키
# ---------------------------------------------------------------------------
say "2/5 맥북 암호화 키"
if [ ! -f "$APP/identity.txt" ]; then
  age-keygen -o "$APP/identity.txt" 2>/dev/null
  info "새 키를 만들었습니다 (양자 내성 ML-KEM-768 + X25519). 이 맥북 밖으로 나가지 않습니다."
else
  info "기존 키를 씁니다."
fi
chmod 600 "$APP/identity.txt"
RECIPIENT="$(age-keygen -y "$APP/identity.txt" | tr -d '\n')"

# ---------------------------------------------------------------------------
# 4) GitHub 레포 두 개
# ---------------------------------------------------------------------------
say "3/5 GitHub 레포"
gh_git() { # gh 로그인으로 git 원격 작업 (전역 git 설정은 바꾸지 않음)
  git -c credential.helper= -c 'credential.helper=!gh auth git-credential' "$@"
}
checkout_repo() { # $1=폴더 $2=owner/repo — 비어 있지 않으면 main 을 받아 옴
  git -C "$1" init -q -b main
  if gh api "repos/$2/commits?per_page=1" >/dev/null 2>&1; then
    gh_git -C "$1" fetch -q --depth 1 "https://github.com/$2.git" main && git -C "$1" checkout -q FETCH_HEAD
  fi
}
commit_push() { # $1=폴더 $2=owner/repo $3=메시지 — 바뀐 게 없으면 1
  git -C "$1" add -A
  git -C "$1" diff --cached --quiet && return 1
  git -C "$1" -c user.name="remote-print" -c user.email="remote-print@users.noreply.github.com" commit -q -m "$3"
  gh_git -C "$1" push -q "https://github.com/$2.git" HEAD:main
}

MAILBOX="$(conf_get MAILBOX)"
[ -n "$MAILBOX" ] || MAILBOX="$(ask "우편함 레포 이름 (Enter = print-mailbox):" print-mailbox)"
case "$MAILBOX" in */*) ;; *) MAILBOX="$OWNER/$MAILBOX" ;; esac
if vis="$(gh repo view "$MAILBOX" --json visibility -q .visibility 2>/dev/null)"; then
  [ "$vis" = "PRIVATE" ] || die "$MAILBOX 가 비공개가 아닙니다($vis). 우편함은 반드시 비공개여야 합니다."
  info "기존 비공개 우편함: $MAILBOX"
else
  gh repo create "$MAILBOX" --private --description "remote-print 우편함 (암호화된 인쇄 요청만 저장)" >/dev/null
  info "비공개 우편함을 만들었습니다: $MAILBOX"
fi

# 우편함 초기 내용 + 맥북 공개키 (휴대폰은 QR 의 해시로 이 공개키를 확인합니다)
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
checkout_repo "$tmp" "$MAILBOX"
mkdir -p "$tmp/queue" "$tmp/devices"
touch "$tmp/queue/.gitkeep" "$tmp/devices/.gitkeep"
printf '%s\n' "$RECIPIENT" >"$tmp/recipient.txt"
cat >"$tmp/README.md" <<'EOF'
# remote-print 우편함

휴대폰이 암호화해 올린 인쇄 요청이 `queue/` 에 쌓입니다. 맥북만 풀 수 있습니다.
이 레포는 반드시 **비공개**로 두세요. 직접 파일을 올려도 인쇄되지 않습니다 (Face ID 서명이 필요).
EOF
if commit_push "$tmp" "$MAILBOX" "remote-print: 우편함 준비"; then info "우편함에 맥북 공개키를 올렸습니다."
else info "우편함이 이미 준비돼 있습니다."; fi
rm -rf "$tmp"

PAGE_REPO="$(conf_get PAGE_REPO)"
[ -n "$PAGE_REPO" ] || PAGE_REPO="$(ask "휴대폰 페이지 레포 이름 (Enter = print-page):" print-page)"
case "$PAGE_REPO" in */*) ;; *) PAGE_REPO="$OWNER/$PAGE_REPO" ;; esac
if ! gh repo view "$PAGE_REPO" >/dev/null 2>&1; then
  gh repo create "$PAGE_REPO" --public --description "remote-print 휴대폰 페이지 (코드만 있고 문서·비밀은 없음)" >/dev/null
  info "휴대폰 페이지 레포를 만들었습니다: $PAGE_REPO (공개, 무료 GitHub Pages)"
fi
tmp="$(mktemp -d)"
checkout_repo "$tmp" "$PAGE_REPO"
cp "$SRC_DIR/web/index.html" "$SRC_DIR/web/app.js" "$SRC_DIR/web/age.js" "$tmp/"
touch "$tmp/.nojekyll"
if commit_push "$tmp" "$PAGE_REPO" "remote-print 휴대폰 페이지 $(git -C "$SRC_DIR" rev-parse --short HEAD 2>/dev/null || echo local)"; then
  info "휴대폰 페이지를 올렸습니다."
else
  info "휴대폰 페이지가 이미 최신입니다."
fi
rm -rf "$tmp"; trap - EXIT
if ! gh api "repos/$PAGE_REPO/pages" >/dev/null 2>&1; then
  gh api -X POST "repos/$PAGE_REPO/pages" -f "source[branch]=main" -f "source[path]=/" >/dev/null
fi
PAGE_URL="$(gh api "repos/$PAGE_REPO/pages" -q .html_url)"
case "$PAGE_URL" in https://*) ;; *) PAGE_URL="https://$PAGE_URL" ;; esac
case "$PAGE_URL" in */) ;; *) PAGE_URL="$PAGE_URL/" ;; esac
RP_ID="${PAGE_URL#https://}"; RP_ID="${RP_ID%%/*}"
ORIGIN="https://$RP_ID"
info "휴대폰 페이지: $PAGE_URL  (처음엔 GitHub 가 배포하는 데 1~2분 걸립니다)"

# ---------------------------------------------------------------------------
# 5) 읽기 전용 키 + 미러 + launchd
# ---------------------------------------------------------------------------
say "4/5 맥북 → 우편함 연결 (읽기 전용)"
if [ ! -f "$KEY" ]; then
  ssh-keygen -q -t ed25519 -N "" -C "remote-print $(scutil --get LocalHostName 2>/dev/null || hostname -s)" -f "$KEY"
fi
pub="$(awk '{print $2}' "$KEY.pub")"
if ! gh repo deploy-key list -R "$MAILBOX" 2>/dev/null | grep -qF "$pub"; then
  gh repo deploy-key add "$KEY.pub" -R "$MAILBOX" -t "remote-print mac (read-only)" >/dev/null
  info "읽기 전용 배포 키를 등록했습니다. 이 맥북은 우편함을 읽기만 합니다."
fi
# GitHub 이 공개한 서버 키를 HTTPS(api.github.com/meta)로 받아 고정합니다. 처음 접속을 그냥 믿지 않습니다.
gh api meta -q '.ssh_keys[]' | sed 's/^/github.com /' >"$APP/known_hosts.new"
[ -s "$APP/known_hosts.new" ] || die "GitHub 서버 키를 받아오지 못했습니다."
mv "$APP/known_hosts.new" "$APP/known_hosts"
# 경로에 공백(Application Support)이 있어 UserKnownHostsFile 값은 큰따옴표로 감쌉니다 (ssh 가 공백으로 나눔).
SSH_CMD="ssh -i '$KEY' -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o 'UserKnownHostsFile=\"$APP/known_hosts\"'"
if [ ! -d "$APP/mailbox.git" ]; then
  for t in 1 2 3 4 5; do  # 새 배포 키가 GitHub 에 반영되기까지 몇 초 걸릴 수 있습니다
    GIT_SSH_COMMAND="$SSH_CMD" git clone -q --bare "git@github.com:$MAILBOX.git" "$APP/mailbox.git" 2>/dev/null && break
    sleep 3
  done
  [ -d "$APP/mailbox.git" ] || die "우편함을 받아오지 못했습니다. 네트워크를 확인하고 다시 실행하세요."
fi
git --git-dir="$APP/mailbox.git" remote set-url origin "git@github.com:$MAILBOX.git"
git --git-dir="$APP/mailbox.git" config core.sshCommand "$SSH_CMD"
git --git-dir="$APP/mailbox.git" fetch -q origin "+refs/heads/main:refs/heads/main" \
  || die "읽기 전용 키로 우편함에 접속하지 못했습니다."
info "키체인·암호 입력 없이 접속됩니다."

# 처음 설치할 때 이미 있던 작업은 인쇄하지 않고 건너뜁니다.
if [ ! -s "$APP/state/done" ]; then
  git --git-dir="$APP/mailbox.git" ls-tree --name-only refs/heads/main queue/ 2>/dev/null \
    | sed -n 's#^queue/##p' | { grep -v '^\.gitkeep$' || true; } \
    | while read -r j; do printf '%s %s skipped\n' "$j" "$(date +%s)"; done >>"$APP/state/done"
fi

{
  echo "# remote-print 설정 (install.sh 가 만듦). KEY=VALUE 만 읽습니다."
  echo "PRINTER=$PRINTER"
  echo "LP_OPTIONS=$LP_OPTIONS"
  echo "MAILBOX=$MAILBOX"
  echo "PAGE_REPO=$PAGE_REPO"
  echo "PAGE_URL=$PAGE_URL"
  echo "RP_ID=$RP_ID"
  echo "ORIGIN=$ORIGIN"
  v="$(conf_get MAX_BYTES)"; echo "MAX_BYTES=${v:-20000000}"
  v="$(conf_get MAX_PER_HOUR)"; echo "MAX_PER_HOUR=${v:-20}"
  v="$(conf_get MAX_AGE_DAYS)"; echo "MAX_AGE_DAYS=${v:-7}"
  for k in MUSE_ACCOUNT MUSE_KV MUSE_URL; do v="$(conf_get $k)"; [ -z "$v" ] || echo "$k=$v"; done
} >"$APP/config.new"
mv "$APP/config.new" "$APP/config"

install -m 700 "$SRC_DIR/lib/rp-worker.sh" "$APP/rp-worker.sh"

say "5/5 백그라운드 작업 등록"
mkdir -p "$HOME/Library/LaunchAgents"
xml() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }
cat >"$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>/bin/bash</string><string>$(xml "$APP/rp-worker.sh")</string></array>
  <key>WorkingDirectory</key><string>$(xml "$APP")</string>
  <key>StartInterval</key><integer>60</integer>
  <key>RunAtLoad</key><true/>
  <key>StandardOutPath</key><string>$(xml "$APP/logs/launchd.log")</string>
  <key>StandardErrorPath</key><string>$(xml "$APP/logs/launchd.log")</string>
</dict>
</plist>
PLIST
chmod 644 "$PLIST"
launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
launchctl bootstrap "gui/$(id -u)" "$PLIST" || die "launchd 등록에 실패했습니다: $PLIST"
info "60초마다 우편함을 확인합니다. 로그: $APP/logs/worker.log"

if [ -n "$(find "$APP/devices" -name '*.pem' 2>/dev/null | head -1)" ] && ! yes_no "휴대폰을 한 대 더 연결할까요?"; then
  say "설치 완료"
  info "휴대폰을 더 연결하려면: ./install.sh --pair"
  exit 0
fi
show_pair_qr
say "설치 완료"
