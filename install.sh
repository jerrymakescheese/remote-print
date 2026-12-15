#!/usr/bin/env bash
#
# remote-print 설치 스크립트 (macOS 전용)
#
# 1) 사용 가능한 프린터를 보여주고
# 2) 프린터 이름을 물어 config.env 를 만들고
# 3) launchd 에이전트(60초마다 실행)를 등록합니다.
#
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
cd "$SCRIPT_DIR"

CONFIG_FILE="$SCRIPT_DIR/config.env"
WORKER="$SCRIPT_DIR/print-worker.sh"
LOG_DIR="$SCRIPT_DIR/logs"
PLIST_LABEL="com.remote-print.worker"
PLIST_PATH="$HOME/Library/LaunchAgents/$PLIST_LABEL.plist"

if [ "$(uname -s)" != "Darwin" ]; then
  echo "이 스크립트는 macOS 전용입니다. (현재: $(uname -s))" >&2
  exit 1
fi

if [ ! -f "$WORKER" ]; then
  echo "print-worker.sh 를 찾을 수 없습니다: $WORKER" >&2
  exit 1
fi

chmod +x "$WORKER"
mkdir -p "$LOG_DIR" "$SCRIPT_DIR/queue" "$SCRIPT_DIR/printed"

# plist 안에 넣을 값을 XML 안전하게 바꿉니다.
xml_escape() {
  printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
}

echo "== remote-print 설치 =="
echo "작업 폴더: $SCRIPT_DIR"
echo

# ---------------------------------------------------------------------------
# 1) 프린터 목록
# ---------------------------------------------------------------------------
if command -v lpstat >/dev/null 2>&1; then
  echo "--- 사용 가능한 프린터 (lpstat -p) ---"
  lpstat -p 2>/dev/null || echo "(프린터 목록을 가져오지 못했습니다)"
  echo
  echo "--- 기본 프린터 (lpstat -d) ---"
  lpstat -d 2>/dev/null || echo "(기본 프린터가 지정되어 있지 않습니다)"
  echo
else
  echo "lpstat 을 찾을 수 없습니다. CUPS 프린터 설정을 확인하세요." >&2
fi

# ---------------------------------------------------------------------------
# 2) config.env
# ---------------------------------------------------------------------------
write_config() {
  local printer="$1"
  {
    echo "# remote-print 설정 파일 (install.sh 가 생성, 커밋되지 않음)"
    echo "# 프린터 큐 이름: 비워 두면 macOS 기본 프린터를 사용합니다."
    echo "PRINTER_NAME=\"$printer\""
    echo "# 인쇄 후 queue/, printed/ 변경을 자동으로 커밋·푸시할지 여부"
    echo "AUTO_PUSH=true"
    echo "# lp 에 추가로 넘길 옵션 (예: \"-o media=A4 -o fit-to-page\")"
    echo "LP_OPTIONS=\"\""
  } >"$CONFIG_FILE"
  echo "config.env 를 만들었습니다: $CONFIG_FILE"
}

if [ -f "$CONFIG_FILE" ]; then
  echo "config.env 가 이미 있습니다. 그대로 사용합니다: $CONFIG_FILE"
  echo "(프린터나 옵션을 바꾸려면 이 파일을 직접 수정하세요.)"
else
  printf '사용할 프린터 이름 (Enter = macOS 기본 프린터 사용): '
  answer=""
  read -r answer || true
  write_config "$answer"
fi
echo

# ---------------------------------------------------------------------------
# 3) launchd 에이전트
# ---------------------------------------------------------------------------
mkdir -p "$HOME/Library/LaunchAgents"

WORKER_XML="$(xml_escape "$WORKER")"
DIR_XML="$(xml_escape "$SCRIPT_DIR")"
LOG_XML="$(xml_escape "$LOG_DIR/launchd.log")"

cat >"$PLIST_PATH" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$PLIST_LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$WORKER_XML</string>
  </array>
  <key>WorkingDirectory</key>
  <string>$DIR_XML</string>
  <key>StartInterval</key>
  <integer>60</integer>
  <key>RunAtLoad</key>
  <true/>
  <key>StandardOutPath</key>
  <string>$LOG_XML</string>
  <key>StandardErrorPath</key>
  <string>$LOG_XML</string>
</dict>
</plist>
PLIST

# 이미 등록되어 있으면 먼저 내립니다.
launchctl bootout "gui/$(id -u)/$PLIST_LABEL" >/dev/null 2>&1 || \
  launchctl unload "$PLIST_PATH" >/dev/null 2>&1 || true

if launchctl bootstrap "gui/$(id -u)" "$PLIST_PATH" 2>/dev/null || \
   launchctl load "$PLIST_PATH" 2>/dev/null; then
  echo "launchd 에이전트를 등록했습니다: $PLIST_PATH"
else
  echo "launchd 등록에 실패했습니다. 수동으로 실행해 보세요:" >&2
  echo "  launchctl load $PLIST_PATH" >&2
  exit 1
fi

echo
echo "설치 완료. 60초마다 queue/ 를 확인해 인쇄합니다."
echo "  로그: $LOG_DIR/print-worker.log, $LOG_DIR/launchd.log"
echo "  지금 한 번 실행: bash \"$WORKER\""
echo "  제거: ./uninstall.sh"
echo
echo "보안 안내: 이 저장소가 Public 이면 queue/ 에 올린 문서를 누구나 볼 수 있습니다."
echo "개인 문서를 인쇄한다면 Private 저장소를 쓰세요. (README 의 '보안 팁' 참고)"
