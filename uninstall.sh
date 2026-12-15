#!/bin/bash
#
# remote-print 제거 (macOS)
#
#   ./uninstall.sh          백그라운드 작업을 멈추고 등록을 지웁니다. 키와 설정은 남깁니다.
#   ./uninstall.sh --purge  맥북의 키·설정·기록까지 모두 지웁니다.
#
# GitHub 의 우편함/페이지 레포와 배포 키는 지우지 않습니다. 필요하면 GitHub 에서 직접 지우세요.
#
set -uo pipefail

LABEL="com.remote-print.worker"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
APP="$HOME/Library/Application Support/remote-print"

[ "$(uname -s)" = "Darwin" ] || { echo "macOS 전용입니다." >&2; exit 1; }

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
rm -f "$PLIST"
echo "백그라운드 작업을 멈추고 지웠습니다: $PLIST"

if [ "${1:-}" = "--purge" ]; then
  rm -rf "$APP"
  echo "맥북의 키·설정·기록을 지웠습니다: $APP"
  echo "GitHub 우편함 레포의 Settings → Deploy keys 에서 'remote-print mac' 키도 지우세요."
else
  echo "키와 설정은 남겨 두었습니다: $APP  (모두 지우려면 ./uninstall.sh --purge)"
fi
