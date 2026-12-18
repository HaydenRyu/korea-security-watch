#!/bin/bash
# launchd kr.jis.news-watch 진입점 — 전용 클론을 30분에 한 번 ff 로 맞춘 뒤 news_watch.py 를 돈다.
# 이 클론은 감시 전용이다(작업·커밋 금지). ff 가 안 되면 pull 을 건너뛰고 지금 코드로 돈다(로그에 남는다).
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STAMP="${KSW_STATE_DIR:-$HOME/Library/Application Support/ksw}/.news_watch_pull"
mkdir -p "$(dirname "$STAMP")"
if [ ! -f "$STAMP" ] || [ -n "$(find "$STAMP" -mmin +30 2>/dev/null)" ]; then
  if git -C "$REPO" pull --ff-only -q 2>&1; then touch "$STAMP"; else echo "news_watch: pull 실패 — 지금 코드로 진행"; fi
fi
echo "[$(date -u +%FT%TZ)] $(git -C "$REPO" rev-parse --short HEAD)"
exec "${KSW_PYTHON:-python3}" "$REPO/scripts/news_watch.py"
