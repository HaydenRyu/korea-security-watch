#!/bin/bash
# JIS 정기 잡을 자동화 맥 launchd 에서 돌리는 진입점(GitHub Actions 대체, 2026-11-24 「호스티드 러너 0」).
# 이 레포는 개인 레포라 조직 self-hosted 러너를 못 쓴다 → impactflow-agents 의 launchd 체계(provision_runner)로 설치한다.
# launchd 라벨 하나(kr.impactflow.jis-jobs, 3분 주기)가 매 틱마다 할 일을 고른다 — 워크플로 5개와 같은 일정:
#
#   notify   매 틱   origin/main 에서 state/outbox.json·reports/*.md 를 바꾼 커밋을 커밋마다 보낸다(notify·reports-notify 의 push 트리거 대체)
#   firms    UTC :00/:15/:30/:45   FIRMS·대기·항행경보·뉴스·훈련·관측 수집 → state/* 커밋·push   (firms.yml)
#   calendar UTC 03·09·15·21시 :10  위험 달력·UCDP(매달 21~28일)·위성영상 글 → data/* 커밋·push  (weekly.yml calendar)
#   watchdog UTC 00·06·12·18시 :23  state/events.jsonl 정체(3~9h) 경보                            (watchdog.yml)
#   summary  UTC 일 11:00           주간 요약 ntfy                                                  (weekly.yml summary)
#   monitor     매시 :07(KST=UTC 분)          무인 claude 가 prompts/monitor.md 수행 → 매시간 소유 파일 커밋·push   (claude.ai 매시간 루틴)
#   background  KST 08:37·14:37·20:37        무인 claude 가 prompts/background.md 수행 → 배경 소유 파일 커밋·push (claude.ai 배경 루틴)
#     두 claude 잡은 JIS_LOCAL_CLAUDE=1 일 때만 돈다(기본 off — claude.ai 루틴이 켜져 있는지 run.sh 는 알 수 없다. 사람이 루틴을 멈추는 순간 켠다).
#     계정은 항상 CLAUDE_CONFIG_DIR=~/.claude-platform(개인 계정 — 루틴과 같은 버킷). 한도·인증 거부는 「보류」: stamp 를 넘기지 않고 다음 틱 재시도.
#
# 수동: run.sh <job> — 그 잡 하나만 즉시(일정 무시). run.sh notify --init = 현재 origin 을 '보낸 지점'으로만 기록.
# 일정 판정(ops/jis-mac/schedule.py)은 「마지막 예정 시각 ≤ 지금」과 기록(stamp)을 비교한다 — 맥이 잠들어 지나친 회차는 깨어난 틱에서 한 번 돈다.
# 처음 설치(기록 없음)에는 notify·calendar·watchdog·summary·monitor·background 를 돌리지 않고 현재 지점만 기록한다(옛 알림 재발송 방지).
#
# 전환 안전장치(이중 실행 방지): 잡마다 대체한 GitHub 워크플로가 켜져 있거나 회차가 진행·대기 중이면 그 잡은 GitHub 몫이다 —
# 돌리지 않고 「했다」로만 기록한다(notify 는 지점을 origin/main 끝으로, 나머지는 stamp). 워크플로를 끄는 순간 그 잡이 넘어온다.
# gh 로 판정이 안 되면 이번 틱 전체를 건너뛴다(rc 3). 전환 순간 ≤3분(한 틱) 사이에 push 된 알림은 양쪽에서 한 번씩 갈 수 있다(누락보다 중복).
set -uo pipefail

ONLY="${1:-}"; [ $# -gt 0 ] && shift
REPO="${JIS_REPO:-$HOME/korea-security-watch-jobbot}"   # 잡 전용 클론(사람 편집 없음 — hard reset 대상)
GH_REPO="HaydenRyu/korea-security-watch"
VENV="${JIS_VENV:-$HOME/.venvs/jis-jobs}"
STATE="${JIS_STATE:-$HOME/.local/state/jis-jobs}"
LOGDIR="$HOME/Library/Logs/impactflow"
LOG="$LOGDIR/jis-jobs.log"
mkdir -p "$LOGDIR" "$STATE"
exec >>"$LOG" 2>&1
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

# 동시 실행 방지(수동 실행과 launchd 틱이 겹칠 때). 잠금은 소유 pid 로 판정한다 — 살아 있으면 건너뛰고, 죽었으면 넘겨받는다.
# 지우는 것도 소유자만(다른 프로세스가 넘겨받은 잠금을 EXIT trap 이 지우지 않게).
LOCK="$STATE/lock.pid"
# shlock(macOS 기본) = 원자적 생성 + 기록된 pid 가 죽었으면 넘겨받기. 지우는 것도 소유자만.
if ! /usr/bin/shlock -f "$LOCK" -p $$; then echo "$(date '+%F %T') 다른 회차(pid $(cat "$LOCK" 2>/dev/null)) 진행 중 — 건너뜀"; exit 0; fi
trap '[ "$(cat "$LOCK" 2>/dev/null)" = "$$" ] && rm -f "$LOCK"' EXIT

# 시크릿: GitHub 시크릿은 읽어 올 수 없어 사람이 이 파일에 옮긴다(README). chmod 600.
ENVF="$HOME/.config/impactflow/jis-jobs.env"
if [ -f "$ENVF" ]; then
  [ "$(stat -f %Lp "$ENVF")" = 600 ] && [ -O "$ENVF" ] || { echo "[실패] $ENVF 는 이 계정 소유·권한 600 이어야 한다 — chmod 600"; exit 1; }
  set -a; . "$ENVF"; set +a
fi

# 정본 인터프리터(provision_runner.sh PY) — 없으면 PATH 의 python3(≥3.11)
BASEPY=/Library/Frameworks/Python.framework/Versions/3.14/bin/python3
[ -x "$BASEPY" ] || BASEPY="$(command -v python3)"
if [ ! -x "$VENV/bin/python" ]; then "$BASEPY" -m venv "$VENV" || { echo "[실패] venv 생성"; exit 1; }; fi
PY="$VENV/bin/python"
# drills_kr 첨부 해석기(firms.yml 과 같은 고정 버전). 한 번만.
[ -f "$VENV/.drills-deps" ] || { "$PY" -m pip install -q olefile==0.47 pypdf==6.14.2 && touch "$VENV/.drills-deps"; } \
  || echo "[경고] 첨부 해석기 설치 실패 — drills 는 본문만"

cd "$REPO" 2>/dev/null || { echo "[실패] 클론 없음: $REPO (provision_runner.sh --bootstrap)"; exit 1; }
# 잡 전용 클론만 hard reset 한다 — 최상위·origin 이 맞지 않으면 멈춘다
[ "$(git rev-parse --show-toplevel 2>/dev/null)" = "$(pwd -P)" ] || { echo "[실패] $REPO 가 레포 최상위가 아님"; exit 1; }
case "$(basename "$REPO")" in *-jobbot) ;; *) echo "[실패] $REPO 는 잡 전용 클론(*-jobbot)이 아님 — 사람 클론은 hard reset 하지 않는다"; exit 1 ;; esac
case "$(git remote get-url origin 2>/dev/null)" in
  *github.com[:/]"$GH_REPO"|*github.com[:/]"$GH_REPO".git) ;;
  *) echo "[실패] $REPO 의 origin 이 $GH_REPO 가 아님 — 잡 전용 클론만 쓴다"; exit 1 ;;
esac

sync_main() {  # 잡 클론을 origin/main 으로 맞춘다(사람 편집 없음)
  git fetch -q origin main || { sleep $((RANDOM % 5 + 3)); git fetch -q origin main; } || return 1
  # main 으로 못 옮기면 멈춘다 — 다른 브랜치를 origin/main 으로 hard reset 하지 않는다
  git checkout -q main 2>/dev/null || git checkout -q -B main origin/main || return 1
  [ "$(git branch --show-current)" = main ] || return 1
  git reset -q --hard origin/main && git clean -qfd -- state data
}

# push_commit "<msg>" <paths…> — firms.yml·weekly.yml commit 스텝과 같은 규칙(-X theirs 재시도 6회).
#   -X theirs = 충돌 칸은 이번 회차 값(rebase 에서 theirs = 다시 얹는 이 회차 커밋). 이 경로들은 그 잡만 쓰고(firms.yml 75행 근거와 같다)
#   GitHub 쪽은 전환 안전장치가 막으므로 늦게 push 하는 쪽이 늦게 수집한 쪽이다. 6회 모두 실패하면 커밋을 refs/jis-unpushed/ 에 남긴다.
push_commit() {
  local msg="$1"; shift
  [ -z "$(git status --porcelain -- "$@")" ] && { echo "unchanged"; return 0; }
  local add=() p
  for p in "$@"; do [ -e "$p" ] && add+=("$p"); done
  [ ${#add[@]} -gt 0 ] && git add ${add[@]+"${add[@]}"}
  local tracked; tracked=$(git ls-files -- "$@")   # 지워진 경로도 반영(추적 안 된 경로를 넘기면 git add -u 가 통째로 거부한다)
  [ -n "$tracked" ] && git add -u -- $tracked
  git -c user.name="jis-jobs[bot]" -c user.email="jis-jobs@users.noreply.github.com" commit -q -m "$msg" || return 1
  local left own i
  left=$(git status --porcelain --untracked-files=no)
  [ -n "$left" ] && { echo "커밋 밖 변경 버림:"; echo "$left"; git reset -q --hard HEAD; }
  own=$(git rev-parse HEAD)
  for i in 1 2 3 4 5 6; do
    git pull --rebase -X theirs -q origin main && git push -q origin HEAD:main && return 0
    git rebase --abort 2>/dev/null || true
    git reset -q --hard "$own"
    sleep $((RANDOM % 15 + 5))
  done
  git update-ref "refs/jis-unpushed/$(date -u +%Y%m%dT%H%M%SZ)" "$own"
  echo "[실패] push 6회 실패 — 커밋 $own 을 refs/jis-unpushed/ 에 보존(다음 동기화가 작업 트리를 되돌린다)"; return 1
}

# due <job> — 이번 틱에 돌 차례인가. 마지막 예정 시각(UTC) 키를 출력하고 rc 0(돌 차례)/1(아님)/2(첫 실행: 기록만)
# 판정 정본 = ops/jis-mac/schedule.py(회귀 tests/test_jis_schedule.py). cwd = 잡 클론.
due() { "$PY" ops/jis-mac/schedule.py "$1" "$STATE/$1.stamp"; }

run_firms() {
  "$PY" scripts/firms.py; local fetch=$?
  "$PY" scripts/air_count.py
  timeout_run 300 "$PY" scripts/navwarn_kr.py || echo "[경고] navwarn_kr 실패"
  timeout_run 180 "$PY" scripts/news_kr.py --public || echo "[경고] news_kr 실패"
  timeout_run 300 "$PY" scripts/drills_kr.py || echo "[경고] drills_kr 실패"
  "$PY" scripts/obs_link.py || echo "[경고] obs_link 실패"
  [ $fetch -ne 0 ] && echo "FIRMS 수집 실패 — state/firms.json 미갱신(직전 값 유지)"
  push_commit "firms: $(date -u +%FT%H:%MZ)" state/firms.json state/firms_cells.json state/air.json state/air.jsonl \
    state/navwarn_kr.json state/news_kr.json state/drills_kr.json state/obs_candidates.json
}

run_calendar() {
  "$PY" scripts/risk_calendar.py || return 1
  local d; d=$(TZ=Asia/Seoul date +%-d)
  if { [ "$d" -ge 21 ] && [ "$d" -le 28 ]; } || [ ! -f data/conflicts.json ] || [ "$ONLY" = calendar ]; then
    "$PY" scripts/ucdp_month.py || echo "[경고] ucdp_month 실패"
  else
    echo "conflicts skip — 매달 21~28일만(오늘 ${d}일)"
  fi
  "$PY" scripts/imagery_feeds.py || echo "[경고] imagery_feeds 실패"
  push_commit "calendar: $(date -u +%FT%H:%MZ)" data/risk_calendar.json data/forecast_prob.json \
    data/forecast_ledger.jsonl data/conflicts.json data/imagery_reports.json
}

run_watchdog() {  # watchdog.yml stale check 와 같은 식
  local out stale hours
  out=$("$PY" - <<'PY'
import json, datetime as dt, pathlib
p = pathlib.Path("state/events.jsonl")
lines = [l for l in p.read_text().splitlines() if l.strip()] if p.exists() else []
if not lines:
    print("0 0"); raise SystemExit
last = dt.datetime.fromisoformat(json.loads(lines[-1])["checked_at"])
h = (dt.datetime.now(dt.timezone.utc) - last).total_seconds() / 3600
print(f"{int(3 <= h < 9)} {h:.1f}")
PY
) || return 1
  stale=${out%% *}; hours=${out#* }
  echo "watchdog stale=$stale hours=$hours"
  # 보내기 실패 = 잡 실패 → stamp 를 남기지 않아 다음 틱에 다시 보낸다
  if [ "$stale" = 1 ]; then "$PY" scripts/ntfy_send.py me "안보 감시 정지" "마지막 확인 ${hours}시간 전. 루틴 상태를 확인하세요." 4 || return 1; fi
  return 0
}

run_summary() {
  local w; w="$("$PY" scripts/weekly_summary.py)" || return 1
  "$PY" scripts/ntfy_send.py me "$(printf '%s' "$w" | "$PY" -c 'import json,sys; print(json.load(sys.stdin)["title"])')" \
    "$(printf '%s' "$w" | "$PY" -c 'import json,sys; print(json.load(sys.stdin)["message"])')" 2
}

# ── 무인 claude 잡(monitor·background) ─────────────────────────────────────────────────────────────
# claude.ai 클라우드 루틴 2개를 대체한다. 분석·판정은 claude 가 지시문대로 하고, 커밋·push 는 run.sh 가 소유 파일만 push_commit 으로 한다
# (지시문 5절의 git add·commit·pull·push 단계는 claude 에게 금지 — 잡 클론의 HEAD·브랜치를 claude 가 옮기지 않게).
# 계정 고정: CLAUDE_CONFIG_DIR=~/.claude-platform(개인 계정). 호스트 계정·토큰 env 를 물려받지 않게 지운다.
# 무인 인증: 키체인 로그인은 수명이 짧다(2호기 실측 12/01 — 「this sign-in ends between 12-06 and 12-09」) → 1년 토큰.
# 토큰 파일 = impactflow-agents 의 계정 디렉터리 단위 장기 토큰과 **같은 파일**(그 레포 claude_runner.token_file("platform") =
# ~/.config/impactflow/claude_oauth_token.platform, 600 — 발급·갱신 = 그 레포 rotate_claude_token.sh --issue --key platform, 만료 경보 =
# 그 레포 헬스체크가 역할표 pinned_accounts 로 이 잡을 범위에 넣는다). 같은 계정 토큰을 두 군데에 두지 않는다.
# JIS_CLAUDE_OAUTH_TOKEN(env 파일)은 토큰 파일이 없을 때만 쓰는 폴백. 디렉터리를 바꿨으면(JIS_CLAUDE_CONFIG_DIR) 그 계정 파일을
# JIS_CLAUDE_TOKEN_FILE 로 직접 지정해야 한다 — 지정이 없으면 platform 파일을 싣지 않는다(다른 계정 토큰이 그 디렉터리를 덮지 않게).
# 결과 3갈래: 성공 → stamp · 보류(한도·인증 거부) → stamp 그대로(다음 틱 재시도, CLAUDE_HOLD_MIN 동안 claude 잡 쉼) ·
# 실패(그 밖 rc≠0·상한 초과·산출물 없음) → 같은 회차 CLAUDE_MAX_TRIES 회까지 다음 틱 재시도, 다 쓰면 포기 기록 후 stamp 를 넘긴다.
CLAUDE_BIN="${JIS_CLAUDE_BIN:-$HOME/.local/bin/claude}"
CLAUDE_CFG="${JIS_CLAUDE_CONFIG_DIR:-$HOME/.claude-platform}"
if [ -n "${JIS_CLAUDE_TOKEN_FILE:-}" ]; then CLAUDE_TOKEN_FILE="$JIS_CLAUDE_TOKEN_FILE"
elif [ -z "${JIS_CLAUDE_CONFIG_DIR:-}" ]; then CLAUDE_TOKEN_FILE="$HOME/.config/impactflow/claude_oauth_token.platform"
else CLAUDE_TOKEN_FILE=""; fi
CLAUDE_MODEL="${JIS_CLAUDE_MODEL:-sonnet}"
CLAUDE_MAX_TRIES=2
CLAUDE_HOLD_MIN=15
MONITOR_OWNED=(state/latest.json state/events.jsonl state/signals.json state/ladder.json state/scenarios.json state/ews.json
               state/outbox.json data/sources.json state/req_cursor data/source_requests.jsonl)   # README 「루틴과 파일 소유」·monitor.md 5절 3
BACKGROUND_OWNED=(state/world.json state/factors.json state/linkage.json state/incidents.json state/theaters.json state/background.json)
# 한도·인증 문구(impactflow-agents src/claude_runner.py _RATE_LIMIT_MARKERS·_ENV_BROKEN_MARKERS 실측 문구에서 옮김) — rc≠0 일 때 출력 말미만 본다
CLAUDE_LIMIT_RE='usage limit|hit your org|out of extra usage|weekly limit|session limit|5-hour limit|five_hour|resets at'
CLAUDE_AUTH_RE='please run /login|invalid api key|oauth token has expired|oauth session expired|failed to authenticate|not logged in|issue with the selected model|does not support this model|no such file or directory'

claude_auth_label() {  # 이번 회차 인증 경로(값은 찍지 않는다): token_file · env_token · config_dir(키체인 로그인)
  if [ -n "$CLAUDE_TOKEN_FILE" ] && [ -s "$CLAUDE_TOKEN_FILE" ]; then echo token_file
  elif [ -n "${JIS_CLAUDE_OAUTH_TOKEN:-}" ]; then echo env_token
  else echo config_dir; fi
}

claude_held() {  # 직전 보류의 쉼 시간 안인가
  local until; until=$(cat "$STATE/claude.hold" 2>/dev/null) || return 1
  [ -n "$until" ] && [ "$(date +%s)" -lt "$until" ]
}

# run_claude_job <job> <지시문> <상한 초> <커밋 메시지 파일> <소유 파일…> — rc 0 성공 · 1 실패 · 4 보류
run_claude_job() {
  local job="$1" prompt="$2" limit="$3" msgf="$4"; shift 4
  local out="$LOGDIR/jis-claude-$job.out" base t0 r el tailtxt auth
  [ -x "$CLAUDE_BIN" ] || { echo "[보류] claude 바이너리 없음: $CLAUDE_BIN"; return 4; }
  [ -d "$CLAUDE_CFG" ] || { echo "[보류] 계정 디렉터리 없음: $CLAUDE_CFG"; return 4; }
  auth=$(claude_auth_label)
  if [ "$auth" = token_file ]; then
    [ "$(stat -f %Lp "$CLAUDE_TOKEN_FILE")" = 600 ] && [ -O "$CLAUDE_TOKEN_FILE" ] \
      || { echo "[보류] 토큰 파일은 이 계정 소유·권한 600 이어야 한다: $CLAUDE_TOKEN_FILE"; return 4; }
  fi
  base=$(git rev-parse HEAD) || return 1
  rm -f run.json bg_run.json .commit_msg .bg_commit_msg   # 지난 회차 찌꺼기(.gitignore — sync_main 의 clean 범위 밖)
  t0=$(date +%s)
  ( # 토큰은 이 서브셸 env 로만(명령행 인자에 싣지 않는다 — ps 노출). 원본 변수는 claude 에게 넘기지 않는다
    unset CLAUDE_CODE_OAUTH_TOKEN
    case "$auth" in
      token_file) CLAUDE_CODE_OAUTH_TOKEN="$(tr -d '[:space:]' < "$CLAUDE_TOKEN_FILE")"; export CLAUDE_CODE_OAUTH_TOKEN ;;
      env_token) export CLAUDE_CODE_OAUTH_TOKEN="$JIS_CLAUDE_OAUTH_TOKEN" ;;
    esac
    timeout_run "$limit" env -u ANTHROPIC_API_KEY -u ANTHROPIC_AUTH_TOKEN -u JIS_CLAUDE_OAUTH_TOKEN \
      CLAUDE_CONFIG_DIR="$CLAUDE_CFG" ENABLE_CLAUDEAI_MCP_SERVERS=false PATH="$VENV/bin:$PATH" \
      "$CLAUDE_BIN" -p "$prompt" --model "$CLAUDE_MODEL" --output-format text --strict-mcp-config --no-session-persistence \
      --allowedTools WebSearch WebFetch Bash Read Write Edit Glob Grep \
      --disallowedTools 'Bash(git add:*)' 'Bash(git commit:*)' 'Bash(git push:*)' 'Bash(git pull:*)' 'Bash(git reset:*)' \
                        'Bash(git checkout:*)' 'Bash(git rebase:*)' 'Bash(git stash:*)' 'Bash(git switch:*)' 'Bash(git merge:*)' \
      </dev/null >"$out" 2>&1 )
  r=$?; el=$(( $(date +%s) - t0 ))
  tailtxt=$(tail -n 15 "$out")
  echo "claude $job rc=$r auth=$auth 경과=${el}s 상한=${limit}s 출력 말미:"; printf '%s\n' "$tailtxt" | sed 's/^/  | /'
  if [ "$r" -ne 0 ]; then
    if printf '%s' "$tailtxt" | grep -qiE "$CLAUDE_LIMIT_RE"; then
      echo $(( $(date +%s) + CLAUDE_HOLD_MIN * 60 )) > "$STATE/claude.hold"; echo "[보류] claude 한도 — 회차 미소진, ${CLAUDE_HOLD_MIN}분 뒤 재시도"; return 4
    fi
    if printf '%s' "$tailtxt" | grep -qiE "$CLAUDE_AUTH_RE"; then
      echo $(( $(date +%s) + CLAUDE_HOLD_MIN * 60 )) > "$STATE/claude.hold"; echo "[보류] claude 인증·환경 거부(사람 확인 필요) — 회차 미소진"; return 4
    fi
    if [ "$r" -ge 128 ]; then echo "[실패] claude $job 상한 ${limit}s 초과로 종료(rc=$r)"; else echo "[실패] claude $job rc=$r"; fi
    return 1
  fi
  : > "$STATE/claude.hold"
  # claude 가 금지를 어기고 커밋했으면 커밋을 풀어 변경만 남긴다(push 는 아래에서 소유 파일만)
  [ "$(git rev-parse HEAD)" = "$base" ] || { echo "[경고] claude 가 HEAD 를 옮김 — soft reset 후 소유 파일만 커밋"; git reset -q --soft "$base"; git reset -q; }
  [ -s "$msgf" ] || { echo "[실패] $msgf 없음 — 판정 스크립트가 돌지 않았다"; return 1; }
  rm -f run.json bg_run.json
  push_commit "$(cat "$msgf")" "$@"
}

monitor_prompt='한국어로 작업한다. 레포의 prompts/monitor.md 를 읽고 그대로 수행하라. 단 이 회차는 로컬 러너(ops/jis-mac/run.sh)가 실행한다: 5절 3단계(git add·commit)와 4단계(pull·push)는 하지 말고 2-2단계(ews.py)까지 끝낸 뒤 멈춘다 — 커밋·push 는 러너가 매시간 소유 파일만 한다. run.json 과 .commit_msg 는 지우지 말고 둔다. git 으로 브랜치·HEAD 를 바꾸지 않는다. 마지막에 diff_state 출력 한 줄을 출력한다.'
background_prompt='한국어로 작업한다. 레포의 prompts/background.md 를 읽고 그대로 수행하라. 단 이 회차는 로컬 러너(ops/jis-mac/run.sh)가 실행한다: 5절 3단계(git add·commit)와 4단계(pull·push)는 하지 말고 2단계(background.py)까지 끝낸 뒤 멈춘다 — 커밋·push 는 러너가 배경 소유 파일만 한다. bg_run.json 과 .bg_commit_msg 는 지우지 말고 둔다. git 으로 브랜치·HEAD 를 바꾸지 않는다. 마지막에 background.py 출력 한 줄을 출력한다.'
run_monitor()    { run_claude_job monitor "$monitor_prompt" "${JIS_MONITOR_LIMIT_S:-2400}" .commit_msg "${MONITOR_OWNED[@]}"; }
run_background() { run_claude_job background "$background_prompt" "${JIS_BACKGROUND_LIMIT_S:-3000}" .bg_commit_msg "${BACKGROUND_OWNED[@]}"; }

claude_try() {  # claude_try <job> <key> — 같은 회차 실패 횟수 +1 후 출력(<job>.fail = "키 횟수")
  local n=0 f="$STATE/$1.fail"
  [ "$(cut -d' ' -f1 "$f" 2>/dev/null)" = "$2" ] && n=$(cut -d' ' -f2 "$f")
  n=$((n + 1)); echo "$2 $n" > "$f"; echo "$n"
}

# notify — 보낸 지점(notify.sha) 이후 origin/main 커밋 중 outbox·보고서를 바꾼 것을 커밋 순서대로 보낸다.
# push 트리거(notify.yml·reports-notify.yml)는 push 마다 그 커밋의 outbox 를 보냈다 — 틱 사이에 여러 push 가 있어도
# 커밋마다 보내 같은 결과를 낸다. 발송 단위(커밋 × 수신처: ntfy 본인 · ntfy 지인 · 웹 푸시 · 보고서 파일)마다 완료를
# notify.done 에 적어 재시도 때 이미 간 것은 다시 보내지 않는다. 실패한 단위가 있으면 지점은 그 커밋에서 멈추고 다음 틱에
# 그 단위만 다시 보낸다. 같은 커밋이 NOTIFY_MAX_TRIES 틱 연속 실패하면 남은 단위를 포기 기록하고 넘어간다.
# main 의 first-parent 줄을 따라 각 커밋을 첫 부모와 비교한다(merge 커밋도 최종 결과를 보낸다 — push 트리거와 같다).
# 지연: 틱(3분) + 같은 틱의 수집 잡 실행 시간(firms 최대 수 분). 3분은 하한이 아니라 틱 간격이다.
# 전환: outbox 단위는 notify.yml, 보고서 단위는 reports-notify.yml 이 GitHub 몫인 동안 「보낸 것」으로만 기록한다(워크플로별 분리).
NOTIFY_MAX_TRIES=10
notify_unit() {  # notify_unit <commit> <unit> <워크플로> cmd… — 끝난 단위는 건너뛰고, GitHub 몫이면 기록만, 성공하면 완료 기록
  local c="$1" u="$2" wf="$3"; shift 3
  grep -qxF "$c $u" "$STATE/notify.done" 2>/dev/null && return 0
  if gha_wf_owned "$wf"; then echo "$c $u" >> "$STATE/notify.done"; return 0; fi
  "$@" || return 1
  echo "$c $u" >> "$STATE/notify.done"
}
split_outbox() {  # split_outbox <outbox> <key> <out> — 수신처 하나만 남긴 outbox(없으면 rc 1)
  "$PY" - "$@" <<'PY'
import json, sys
box = json.load(open(sys.argv[1])); key = sys.argv[2]
if not box.get(key): sys.exit(1)
json.dump({key: box[key], "link": box.get("link")}, open(sys.argv[3], "w"), ensure_ascii=False)
PY
}
run_notify() {
  local f="$STATE/notify.sha" from head c tmp rc=0 r title tries crc list files reps key
  head=$(git rev-parse origin/main) || return 1
  if [ ! -s "$f" ] || [ "${1:-}" = "--init" ]; then echo "$head" > "$f"; : > "$STATE/notify.done"; : > "$STATE/notify.tries"; echo "notify 지점 초기화 $head"; return 0; fi
  from=$(cat "$f")
  git merge-base --is-ancestor "$from" "$head" 2>/dev/null || { echo "[경고] notify 지점 $from 이 origin/main 조상이 아님 — 재초기화"; echo "$head" > "$f"; return 0; }
  list=$(git rev-list --reverse --first-parent "$from..$head" -- state/outbox.json 'reports/*.md') || { echo "[실패] notify 커밋 목록 조회"; return 1; }
  tmp=$(mktemp -d "$STATE/notify.XXXXXX")
  for c in $list; do
    crc=0
    files=$(git diff-tree --no-commit-id --name-only -r -m --first-parent "$c" -- state/outbox.json) || { echo "[실패] diff-tree $c"; rc=1; break; }
    if [ -n "$files" ]; then
      git show "$c:state/outbox.json" > "$tmp/outbox.json" || { rc=1; break; }
      for key in me friends; do
        split_outbox "$tmp/outbox.json" "$key" "$tmp/outbox.$key.json" || continue
        notify_unit "$c" "ntfy:$key" notify.yml "$PY" scripts/ntfy_send.py outbox "$tmp/outbox.$key.json" || { echo "[경고] ntfy $key 실패($c)"; crc=1; }
      done
      notify_unit "$c" webpush notify.yml "$PY" scripts/push_send.py outbox "$tmp/outbox.json" || { echo "[경고] 웹 푸시 실패($c)"; crc=1; }   # 채널은 독립(notify.yml 과 같다)
    fi
    reps=$(git diff-tree --no-commit-id --name-only --diff-filter=AM -r -m --first-parent "$c" -- 'reports/*.md') || { echo "[실패] diff-tree $c"; rc=1; break; }
    for r in $reps; do
      title=$(git show "$c:$r" | head -1 | sed 's/^# *//')
      notify_unit "$c" "report:$r" reports-notify.yml "$PY" scripts/ntfy_send.py me "JIS 보고서" "${title} — https://github.com/HaydenRyu/korea-security-watch/blob/main/${r}" 3 \
        || { echo "[경고] 보고서 알림 실패($c $r)"; crc=1; }
    done
    if [ $crc -ne 0 ]; then
      tries=$(grep -cxF "$c" "$STATE/notify.tries" 2>/dev/null); tries=$(( ${tries:-0} + 1 ))
      echo "$c" >> "$STATE/notify.tries"
      if [ "$tries" -lt "$NOTIFY_MAX_TRIES" ]; then rc=1; break; fi
      echo "[실패] notify $c ${tries}틱 연속 실패 — 남은 발송 포기하고 다음 커밋으로"; rc=1
    fi
    echo "$c" > "$f"
  done
  [ $rc -eq 0 ] && { echo "$head" > "$f"; : > "$STATE/notify.done"; : > "$STATE/notify.tries"; }
  rm -rf "$tmp"
  return $rc
}

# GitHub 몫 판정 — gha_owned <job>: 0 = 아직 GitHub 몫(워크플로 켜짐 또는 회차 진행·대기), 1 = launchd 몫.
# 틱마다 gh 로 한 번 읽는다(load_gha). 판정 불가는 load_gha 가 rc≠0 로 틱 전체를 멈춘다.
GHA_ACTIVE=""; GHA_BUSY=""
load_gha() {
  GHA_ACTIVE=$(gh api "repos/$GH_REPO/actions/workflows?per_page=100" \
      --jq '.workflows[] | select(.state == "active") | .path | split("/") | last' 2>/dev/null) || return 1
  GHA_BUSY=$( { gh api "repos/$GH_REPO/actions/runs?status=in_progress&per_page=100" --jq '.workflow_runs[].path' &&
               gh api "repos/$GH_REPO/actions/runs?status=queued&per_page=100" --jq '.workflow_runs[].path'; } 2>/dev/null \
             | sed 's#.*/##; s#@.*##') || return 1
}
gha_wf_owned() {  # gha_wf_owned <워크플로 파일> — 켜져 있거나 회차 진행·대기 중
  printf '%s\n' "$GHA_ACTIVE" "$GHA_BUSY" | grep -qxF "$1"
}
gha_owned() {
  local wf
  case "$1" in
    firms) set -- firms.yml ;;
    calendar|summary) set -- weekly.yml ;;
    watchdog) set -- watchdog.yml ;;
    notify) return 1 ;;   # notify 는 단위마다 워크플로별로 가른다(notify_unit)
    monitor|background) return 1 ;;   # GitHub 워크플로가 아니라 claude.ai 루틴 몫 — JIS_LOCAL_CLAUDE 로 가른다
  esac
  for wf in "$@"; do
    gha_wf_owned "$wf" && return 0
  done
  return 1
}

timeout_run() {  # timeout_run <초> cmd… — GNU timeout 없이(macOS) 상한
  local s="$1"; shift
  "$@" & local p=$!
  ( sleep "$s"; kill "$p" 2>/dev/null ) & local w=$!
  wait "$p"; local r=$?
  kill "$w" 2>/dev/null; wait "$w" 2>/dev/null
  return $r
}

echo "=== $(date '+%F %T') 틱 only=[$ONLY]"
command -v gh >/dev/null || { echo "[실패] gh CLI 없음"; exit 3; }
load_gha || { echo "[보류] GitHub 워크플로 상태 판정 불가(gh) — 이중 실행 방지로 이번 틱 건너뜀"; exit 3; }
sync_main || { echo "[실패] origin 동기화 실패"; exit 1; }

rc=0
if [ -n "$ONLY" ]; then
  case "$ONLY" in
    notify) run_notify "$@" || rc=1 ;;
    firms|calendar|watchdog|summary)
            if gha_owned "$ONLY"; then echo "[대기] $ONLY 는 아직 GitHub 몫 — 건너뜀"; exit 0; fi
            "run_$ONLY" || rc=1 ;;
    monitor|background)
            if [ "${JIS_LOCAL_CLAUDE:-0}" != 1 ] && [ "${1:-}" != --force ]; then
              echo "[대기] JIS_LOCAL_CLAUDE≠1 — claude.ai 루틴 몫(이중 실행 방지). 루틴을 멈췄으면 env 에 JIS_LOCAL_CLAUDE=1 또는 --force"; exit 0
            fi
            "run_$ONLY"; r=$?; [ $r -eq 0 ] || rc=$r ;;
    *) echo "[!] 알 수 없는 job '$ONLY' (notify|firms|calendar|watchdog|summary|monitor|background)"; exit 2 ;;
  esac
  echo "=== $(date '+%F %T') 종료 rc=$rc"; exit $rc
fi

run_notify || { echo "[실패] notify"; rc=1; }
# claude 잡은 마지막(한 회차가 수십 분 — 그동안 잠금을 쥐어 다음 틱들은 건너뛴다. 수집 잡이 먼저 돌아 claude 가 새 state 를 읽는다)
for job in firms calendar watchdog summary monitor background; do
  key=$(due "$job"); d=$?
  if [ $d -eq 0 ] && gha_owned "$job"; then echo "$key" > "$STATE/$job.stamp"; echo "[대기] $job ($key) 은 GitHub 몫 — 기록만"; continue; fi
  case "$job" in monitor|background)
    if [ $d -eq 0 ] && [ "${JIS_LOCAL_CLAUDE:-0}" != 1 ]; then echo "$key" > "$STATE/$job.stamp"; echo "[대기] $job ($key) 은 claude.ai 루틴 몫(JIS_LOCAL_CLAUDE≠1) — 기록만"; continue; fi
    if [ $d -eq 0 ] && claude_held; then echo "[보류] $job ($key) — 직전 claude 보류 쉼 시간 안, 다음 틱에"; continue; fi ;;
  esac
  case $d in
    0) echo "--- $job ($key)"
       "run_$job"; r=$?
       case "$job:$r" in
         *:0) echo "$key" > "$STATE/$job.stamp"; : > "$STATE/$job.fail" ;;
         monitor:4|background:4) echo "[보류] $job ($key) — stamp 유지, 다음 틱 재시도" ;;
         monitor:*|background:*)
            n=$(claude_try "$job" "$key"); rc=1
            if [ "$n" -ge "$CLAUDE_MAX_TRIES" ]; then echo "$key" > "$STATE/$job.stamp"; echo "[실패] $job ($key) ${n}회 실패 — 이 회차 포기, 다음 예정 시각에"
            else echo "[실패] $job ($key) ${n}/${CLAUDE_MAX_TRIES} — 다음 틱 재시도"; fi ;;
         *) echo "[실패] $job"; rc=1 ;;
       esac
       sync_main || { echo "[실패] origin 동기화 실패 — 남은 잡은 다음 틱에"; rc=1; break; }
       # claude 회차가 outbox 를 push 했으면 다음 틱(≥3분 + 남은 잡 시간)까지 기다리지 않고 바로 보낸다
       case "$job" in monitor|background) run_notify || { echo "[실패] notify(claude 회차 뒤)"; rc=1; } ;; esac ;;
    2) echo "$key" > "$STATE/$job.stamp"; echo "$job 첫 실행 — 지점 $key 만 기록" ;;
  esac
done
echo "=== $(date '+%F %T') 종료 rc=$rc"
exit $rc
