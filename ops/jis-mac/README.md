# JIS 정기 잡 — 자동화 맥 launchd (GitHub Actions 대체)

2026-11-24 「GitHub 호스티드 러너 0」 지시. 이 레포는 개인 레포라 조직 self-hosted 러너를 쓸 수 없어 GitHub Actions
워크플로 5개(firms·weekly·watchdog·notify·reports-notify)를 2호기(worker) launchd 잡 하나 `kr.impactflow.jis-jobs` 로 옮긴다.
설치·감시는 impactflow-agents 의 launchd 체계(`provision_runner.sh`·`config/host_roles.yaml`·`launchd_healthcheck`)를 쓴다.

| GitHub Actions | launchd(run.sh) | 일정 |
|---|---|---|
| firms.yml | firms | UTC :00/:15/:30/:45 |
| weekly.yml calendar | calendar | UTC 03·09·15·21시 :10 |
| weekly.yml summary | summary | UTC 일 11:00 |
| watchdog.yml | watchdog | UTC 00·06·12·18시 :23 |
| claude.ai 매시간 루틴 | monitor(무인 claude, `JIS_LOCAL_CLAUDE=1` 일 때만) | 매시 :07 |
| claude.ai 배경 루틴 | background(무인 claude, `JIS_LOCAL_CLAUDE=1` 일 때만) | KST 08:37·14:37·20:37 (UTC 23·05·11시 :37) |
| notify.yml · reports-notify.yml (push 트리거) | notify | 3분 틱마다 origin/main 의 새 커밋을 커밋 단위로(first-parent · 지연 = 틱 + 같은 틱 수집 잡 시간) |

## 전환 안전장치
잡마다 대체한 GitHub 워크플로(firms → firms.yml · calendar·summary → weekly.yml · watchdog → watchdog.yml · notify → notify.yml·reports-notify.yml)가
**켜져 있거나 회차가 진행·대기 중이면 그 잡은 GitHub 몫**이다 — run.sh 는 돌리지 않고 「했다」로만 기록한다(notify 는 단위마다: outbox = notify.yml · 보고서 = reports-notify.yml).
gh 로 판정이 안 되면 그 틱 전체를 건너뛴다(rc 3). 그래서 설치 순서와 상관없이 이중 수집·이중 알림이 없고, **워크플로를 끄는 순간 그 잡이 넘어온다**
(끄는 순간 ≤3분 사이에 push 된 알림만 양쪽에서 한 번씩 갈 수 있다 — 누락보다 중복).
notify 는 커밋 × 수신처(ntfy 본인 · ntfy 지인 · 웹 푸시 · 보고서) 단위로 완료를 적어 실패한 단위만 다시 보낸다(10틱 연속 실패하면 포기 기록 후 다음 커밋).
push 6회 실패한 수집 커밋은 `refs/jis-unpushed/<시각>` 에 남는다. 잡 클론이 main 으로 옮겨지지 않으면 hard reset 하지 않고 멈춘다.

## 무인 claude 잡(monitor·background) — claude.ai 루틴 대체
- 일정 판정 정본 `schedule.py`(회귀 `tests/test_jis_schedule.py`). 다른 잡과 같은 stamp 방식 — 잠든 회차는 깨어난 틱에서 1회.
- **`JIS_LOCAL_CLAUDE=1` 일 때만 돈다(기본 off).** claude.ai 루틴이 켜져 있는지는 run.sh 가 판정할 수 없어서다. off 인 동안은 「[대기] … claude.ai 루틴 몫」 기록만 한다.
- 계정 = 항상 `CLAUDE_CONFIG_DIR=~/.claude-platform`(개인 계정 — 루틴과 같은 버킷). `ANTHROPIC_API_KEY`·`CLAUDE_CODE_OAUTH_TOKEN`·`ANTHROPIC_AUTH_TOKEN` 은 지우고 부른다(호스트 계정으로 새지 않게).
  **인증**: 키체인 로그인은 launchd(gui) 문맥에서만 읽히고(ssh 세션은 「Not logged in」) 수명이 짧다 — 2호기 12/01 실측 「this sign-in ends between 2026-12-06 and 12-09」.
  그래서 1년 토큰을 쓴다 — 토큰 파일 = `~/.config/impactflow/claude_oauth_token.platform`(600). impactflow-agents 의 계정 디렉터리 단위 장기 토큰과
  **같은 파일**이다(발급·갱신 = 2호기 GUI 터미널 `~/impactflow-agents-runner/agents/shared/workspace/scripts/rotate_claude_token.sh --issue --key platform`,
  사람은 브라우저 승인만 · 만료 경보 = 그 레포 헬스체크, 역할표 `pinned_accounts`). run.sh 는 그 파일을 읽어 claude 에 `CLAUDE_CODE_OAUTH_TOKEN` 으로만 넘긴다
  (서브셸 env, 인자 노출 없음 · 로그엔 `auth=token_file|env_token|config_dir` 경로 라벨만). env 파일 `JIS_CLAUDE_OAUTH_TOKEN` 은 토큰 파일이 없을 때만 쓰는 폴백.
  `JIS_CLAUDE_CONFIG_DIR` 로 디렉터리를 바꾸면 platform 파일은 싣지 않는다 — 그 계정 파일을 `JIS_CLAUDE_TOKEN_FILE` 로 지정한다(다른 계정 토큰 혼입 금지).
  바이너리 `~/.local/bin/claude`, `--model sonnet`, `--allowedTools WebSearch WebFetch Bash Read Write Edit Glob Grep` + git 쓰기 명령 금지, MCP 없음.
- claude 는 지시문의 판정 단계까지만 하고(5절 git 단계 금지) **커밋·push 는 run.sh 가 소유 파일만** `push_commit`(-X theirs 6회)으로 한다 — 파일 소유는 상위 README 「루틴과 파일 소유」. claude 가 HEAD 를 옮겼으면 soft reset 후 소유 파일만 싣는다.
- 결과: 성공 → stamp · **보류**(rc≠0 이고 출력 말미에 한도·인증 문구) → stamp 유지, 15분 쉰 뒤 다음 틱 재시도(같은 회차 중복 없음) ·
  **실패**(그 밖 rc≠0, 상한 초과 — 매시간 40분 · 배경 50분, 판정 파일 없음) → 같은 회차 2회까지 재시도 후 포기 기록. 로그에 rc·경과초·출력 말미 15줄, 전문은 `~/Library/Logs/impactflow/jis-claude-<job>.out`(마지막 회차).
- 매시간·배경은 기존 잠금(shlock) 안에서 수집 잡 뒤에 순차로 돈다. 회차가 끝나면 notify 를 바로 한 번 더 돌린다(outbox 지연 최소화).
  대가: claude 회차(보통 10~30분) 동안 다음 틱들은 「다른 회차 진행 중」으로 건너뛰어 firms(15분)·notify 가 그만큼 늦는다.
- 수동: `run.sh monitor --force` / `run.sh background --force`(플래그 off 에서도 한 번 — 루틴과 겹치지 않을 때만).

## 설치(2호기, 사람)
선행: impactflow-agents PR #218(provision_runner REPOS·PLIST_SRC·remote_of 등재, host_roles worker 라벨) 머지 + 2호기 러너 클론 pull.
1. 시크릿: `jis-jobs.env.example` 을 `~/.config/impactflow/jis-jobs.env` 로 복사해 레포 시크릿과 같은 값을 채우고 `chmod 600`.
2. 잡 전용 클론: `cd ~/impactflow-agents-runner/agents/shared/workspace && scripts/provision_runner.sh --bootstrap`
   (REPOS 의 `korea-security-watch-jobbot` 을 받는다 — 원격 HaydenRyu/korea-security-watch). push·워크플로 상태 조회 자격 = 그 맥의 gh 신원.
3. 첫 지점 기록(옛 알림 재발송 방지): `bash ~/korea-security-watch-jobbot/ops/jis-mac/run.sh notify --init`
4. 설치: `scripts/provision_runner.sh --install-one kr.impactflow.jis-jobs` — 워크플로가 켜져 있는 동안 틱은 「[대기]」 기록만 한다.
5. 전환(워크플로): 워크플로 5개를 끈다(`gh workflow disable <파일> -R HaydenRyu/korea-security-watch`) → `tail -f ~/Library/Logs/impactflow/jis-jobs.log` 에서
   firms 커밋 1회 확인.

6. 전환(claude 루틴): claude.ai(hyokwon.ryu 계정)에서 매시간·배경 루틴 2개를 일시중지 → 같은 때 `jis-jobs.env` 에 `JIS_LOCAL_CLAUDE=1` →
   다음 :07 회차에 로그 `claude monitor rc=0` 와 `watch:` 커밋 확인(배경은 다음 :37 회차). 되돌리기 = 플래그를 지우고 루틴을 다시 켠다.

롤백 = `launchctl bootout gui/$(id -u)/kr.impactflow.jis-jobs` 후 워크플로를 다시 켠다(켜기만 해도 그 잡은 다시 GitHub 몫으로 물러난다).
