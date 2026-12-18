#!/bin/bash
# 국내 언론 새 기사 감시(scripts/news_watch.py)를 이 맥의 launchd 에 2분 주기로 설치한다.
# 감시 전용 클론에서 실행한다(정본 클론은 CCTV 잡이 쓰고, 이 잡은 스스로 pull 한다):
#   git clone https://github.com/HaydenRyu/korea-security-watch ~/korea-security-watch-newswatch
#   bash ~/korea-security-watch-newswatch/scripts/install_news_watch.sh            설치·갱신
#   bash ~/korea-security-watch-newswatch/scripts/install_news_watch.sh --remove   제거
# 루틴 호출 설정 = ~/.config/ksw/routine_fire(권한 600, JSON {"url","token"}). 없으면 dry 모드로 기록만 한다.
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LABEL=kr.jis.news-watch
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
if [ "${1:-}" = "--remove" ]; then rm -f "$PLIST"; echo "removed"; exit 0; fi
F="$HOME/.config/ksw/routine_fire"
if [ -e "$F" ] && [ "$(stat -f %Lp "$F")" != "600" ]; then echo "$F 권한이 600 이 아니다"; exit 2; fi
PY="$(command -v python3)"
cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>/bin/bash</string><string>$REPO/scripts/news_watch.sh</string></array>
  <key>EnvironmentVariables</key><dict><key>KSW_PYTHON</key><string>$PY</string></dict>
  <key>StartInterval</key><integer>120</integer>
  <key>RunAtLoad</key><true/>
  <key>Nice</key><integer>10</integer>
  <key>StandardOutPath</key><string>$HOME/Library/Logs/jis-news-watch.log</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/jis-news-watch.log</string>
</dict></plist>
PL
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "installed $LABEL ($REPO) — $( [ -e "$F" ] && echo fire || echo dry )"
