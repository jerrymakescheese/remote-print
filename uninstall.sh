#!/usr/bin/env bash
#
# remote-print 제거 스크립트 (macOS 전용)
#
# launchd 에이전트를 내리고 plist 파일을 삭제합니다.
# config.env, queue/, printed/, logs/ 는 남겨 둡니다 (필요하면 직접 지우세요).
#
set -uo pipefail

PLIST_LABEL="com.remote-print.worker"
PLIST_PATH="$HOME/Library/LaunchAgents/$PLIST_LABEL.plist"

if [ "$(uname -s)" != "Darwin" ]; then
  echo "이 스크립트는 macOS 전용입니다. (현재: $(uname -s))" >&2
  exit 1
fi

if [ -f "$PLIST_PATH" ]; then
  launchctl bootout "gui/$(id -u)/$PLIST_LABEL" 2>/dev/null || \
    launchctl unload "$PLIST_PATH" 2>/dev/null || true
  rm -f "$PLIST_PATH"
  echo "launchd 에이전트를 제거했습니다: $PLIST_PATH"
else
  echo "등록된 launchd 에이전트가 없습니다: $PLIST_PATH"
fi

# 혹시 남아 있는 실행 중 작업 정리
launchctl remove "$PLIST_LABEL" 2>/dev/null || true

echo "제거 완료. config.env, queue/, printed/, logs/ 는 그대로 두었습니다."
