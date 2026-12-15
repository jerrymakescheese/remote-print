#!/usr/bin/env bash
#
# remote-print worker
#
# queue/ 에 들어온 인쇄 가능한 파일을 macOS 기본 프린터(또는 config.env 에 지정한 프린터)로
# 인쇄하고, 인쇄가 끝난 파일은 printed/ 로 옮깁니다.
# launchd(install.sh)가 60초마다 이 스크립트를 실행하며, 직접 실행해도 됩니다.
#
set -uo pipefail

# ---------------------------------------------------------------------------
# 기본 설정
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
cd "$SCRIPT_DIR" || exit 1

CONFIG_FILE="$SCRIPT_DIR/config.env"
QUEUE_DIR="$SCRIPT_DIR/queue"
PRINTED_DIR="$SCRIPT_DIR/printed"
LOG_DIR="$SCRIPT_DIR/logs"
LOG_FILE="$LOG_DIR/print-worker.log"
LOCK_DIR="$LOG_DIR/.print-worker.lock"
LOCK_STALE_SECONDS=600

PRINTER_NAME=""        # 비어 있으면 macOS 기본 프린터 사용
AUTO_PUSH=true         # true 이면 인쇄 후 queue/, printed/ 변경을 자동 커밋·푸시
LP_OPTIONS=""          # lp 에 그대로 넘길 추가 옵션 (예: "-o media=A4 -o fit-to-page")

if [ -f "$CONFIG_FILE" ]; then
  # shellcheck disable=SC1090
  . "$CONFIG_FILE"
fi

# 따옴표 없는 true/yes/on 도 받아줍니다.
case "${AUTO_PUSH:-true}" in
  true|TRUE|True|yes|YES|on|ON|1) AUTO_PUSH=true ;;
  *) AUTO_PUSH=false ;;
esac

mkdir -p "$QUEUE_DIR" "$PRINTED_DIR" "$LOG_DIR" 2>/dev/null || exit 1

log() {
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG_FILE"
}

# ---------------------------------------------------------------------------
# 중복 실행 방지 (launchd + 수동 실행이 겹칠 때)
# ---------------------------------------------------------------------------
take_lock() {
  mkdir "$LOCK_DIR" 2>/dev/null || return 1
  printf '%s\n' "$$" >"$LOCK_DIR/pid" 2>/dev/null || true
  printf '%s\n' "$(date +%s)" >"$LOCK_DIR/started_at" 2>/dev/null || true
  trap 'rm -rf "$LOCK_DIR" 2>/dev/null' EXIT INT TERM HUP
  return 0
}

# 잠금 폴더 안의 숫자 파일을 읽습니다 (없거나 깨졌으면 0).
read_number() {
  local v
  v="$(cat "$1" 2>/dev/null || true)"
  case "$v" in
    ''|*[!0-9]*) printf '0\n' ;;
    *) printf '%s\n' "$v" ;;
  esac
}

acquire_lock() {
  take_lock && return 0

  # 잠금이 남아 있으면: 소유 프로세스가 죽었거나, 너무 오래된 경우에만 회수합니다.
  local holder started age
  holder="$(read_number "$LOCK_DIR/pid")"
  started="$(read_number "$LOCK_DIR/started_at")"
  if [ "$started" -gt 0 ]; then
    age=$(( $(date +%s) - started ))
  else
    age=$(( ${LOCK_STALE_SECONDS} + 1 ))
  fi

  if [ "$age" -gt "$LOCK_STALE_SECONDS" ] || { [ "$holder" -gt 0 ] && ! kill -0 "$holder" 2>/dev/null; }; then
    log "WARN 남아 있던 잠금을 회수합니다 (pid=${holder}, ${age}s 경과): $LOCK_DIR"
    rm -rf "$LOCK_DIR" 2>/dev/null || true
    take_lock && return 0
  fi
  return 1
}

if ! acquire_lock; then
  log "다른 worker 가 실행 중입니다. 이번 주기는 건너뜁니다."
  exit 0
fi

# ---------------------------------------------------------------------------
# 도구 확인
# ---------------------------------------------------------------------------
if ! command -v lp >/dev/null 2>&1; then
  log "ERROR lp 명령을 찾을 수 없습니다. macOS 에서 실행해야 합니다."
  exit 1
fi

# ---------------------------------------------------------------------------
# 1) 최신 커밋 받아오기
# ---------------------------------------------------------------------------
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  if [ -n "$(git remote 2>/dev/null)" ]; then
    if ! git pull --rebase --autostash --quiet >>"$LOG_FILE" 2>&1; then
      log "WARN git pull 실패 (충돌 또는 네트워크 문제). 로컬 파일로 계속 진행합니다."
      # rebase 가 끝나지 않은 상태로 남으면 다음 단계의 커밋이 실패하므로 되돌립니다.
      git rebase --abort >>"$LOG_FILE" 2>&1 || true
    fi
  fi
else
  log "WARN git 저장소가 아닙니다. pull/자동 푸시를 건너뜁니다: $SCRIPT_DIR"
fi

# ---------------------------------------------------------------------------
# 2) queue/ 스캔
# ---------------------------------------------------------------------------
shopt -s nullglob nocaseglob
files=(
  "$QUEUE_DIR"/*.pdf
  "$QUEUE_DIR"/*.png
  "$QUEUE_DIR"/*.jpg
  "$QUEUE_DIR"/*.jpeg
  "$QUEUE_DIR"/*.txt
  "$QUEUE_DIR"/*.ps
)
shopt -u nocaseglob

queue=()
for f in ${files[@]+"${files[@]}"}; do
  [ -f "$f" ] || continue
  base="$(basename -- "$f")"
  case "$base" in
    .*|.gitkeep) continue ;;   # 숨김 파일과 .gitkeep 은 건너뜁니다.
  esac
  queue+=("$f")
done

if [ "${#queue[@]}" -eq 0 ]; then
  exit 0   # 인쇄할 것이 없으면 조용히 종료
fi

log "queue 에서 ${#queue[@]}개 파일을 찾았습니다."

# ---------------------------------------------------------------------------
# 3) 인쇄
# ---------------------------------------------------------------------------
lp_args=()
if [ -n "$PRINTER_NAME" ]; then
  lp_args+=(-d "$PRINTER_NAME")
fi
if [ -n "$LP_OPTIONS" ]; then
  read -r -a extra_opts <<<"$LP_OPTIONS" || true
  if [ "${#extra_opts[@]}" -gt 0 ]; then
    lp_args+=("${extra_opts[@]}")
  fi
fi

printed_count=0
failed_count=0

unique_destination() {
  # printed/ 안에서 겹치지 않는 경로를 만듭니다.
  local src="$1"
  local name dest base ext
  name="$(basename -- "$src")"
  dest="$PRINTED_DIR/$name"
  if [ -e "$dest" ]; then
    if [[ "$name" == *.* && "$name" != .* ]]; then
      base="${name%.*}"
      ext=".${name##*.}"
    else
      base="$name"
      ext=""
    fi
    dest="$PRINTED_DIR/${base}-$(date '+%Y%m%d-%H%M%S')${ext}"
    local n=1
    while [ -e "$dest" ]; do
      dest="$PRINTED_DIR/${base}-$(date '+%Y%m%d-%H%M%S')-${n}${ext}"
      n=$((n + 1))
    done
  fi
  printf '%s\n' "$dest"
}

for f in "${queue[@]}"; do
  base="$(basename -- "$f")"
  if lp ${lp_args[@]+"${lp_args[@]}"} "$f" >>"$LOG_FILE" 2>&1; then
    dest="$(unique_destination "$f")"
    if mv -n -- "$f" "$dest" 2>>"$LOG_FILE"; then
      printed_count=$((printed_count + 1))
      log "OK 인쇄 및 보관: $base -> $(basename -- "$dest")"
    else
      failed_count=$((failed_count + 1))
      log "ERROR 인쇄는 됐지만 printed/ 로 옮기지 못했습니다: $base"
    fi
  else
    failed_count=$((failed_count + 1))
    log "ERROR 인쇄 실패, queue/ 에 그대로 남겨둡니다: $base"
  fi
done

log "완료: 인쇄 ${printed_count}건, 실패 ${failed_count}건."

# ---------------------------------------------------------------------------
# 4) 자동 커밋·푸시
# ---------------------------------------------------------------------------
if [ "$printed_count" -eq 0 ]; then
  exit 0
fi

if [ "$AUTO_PUSH" != "true" ]; then
  log "AUTO_PUSH=false 이므로 커밋하지 않습니다."
  exit 0
fi

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  exit 0
fi

# printed/ 는 새로 생긴 파일까지 모두, queue/ 는 추적 중이던 파일의 삭제만 반영합니다.
# (queue/ 에 실수로 들어온 추적되지 않은 파일을 저장소에 올리지 않기 위해)
git add -A -- printed >>"$LOG_FILE" 2>&1
git add -u -- queue >>"$LOG_FILE" 2>&1

if git diff --cached --quiet; then
  log "커밋할 변경 사항이 없습니다."
  exit 0
fi

if ! git -c user.name="${GIT_AUTHOR_NAME:-$(git config user.name || echo remote-print)}" \
        -c user.email="${GIT_AUTHOR_EMAIL:-$(git config user.email || echo remote-print@localhost)}" \
        commit -m "chore: printed ${printed_count} file(s)" >>"$LOG_FILE" 2>&1; then
  log "ERROR 커밋에 실패했습니다."
  exit 1
fi

if [ -n "$(git remote 2>/dev/null)" ]; then
  if git push --quiet >>"$LOG_FILE" 2>&1; then
    log "OK 커밋·푸시 완료: chore: printed ${printed_count} file(s)"
  else
    log "ERROR 푸시에 실패했습니다. 다음 주기에 다시 시도합니다. (git 자격 증명/네트워크 확인)"
  fi
fi

exit 0
