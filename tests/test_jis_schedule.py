"""ops/jis-mac 일정 판정(schedule.py)과 run.sh 의 claude 잡 배선 회귀."""
import datetime as dt
import importlib.util
import os
import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCHED = ROOT / "ops" / "jis-mac" / "schedule.py"
RUN_SH = ROOT / "ops" / "jis-mac" / "run.sh"

spec = importlib.util.spec_from_file_location("jis_schedule", SCHED)
sched = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sched)

UTC = dt.timezone.utc


def T(s):
    return dt.datetime.fromisoformat(s).replace(tzinfo=UTC)


def test_monitor_hourly_07():
    assert sched.key_of(sched.last_slot("monitor", T("2026-12-01T05:07"))) == "2026-12-01T05:07Z"
    assert sched.key_of(sched.last_slot("monitor", T("2026-12-01T05:59"))) == "2026-12-01T05:07Z"
    # :07 전이면 직전 시의 :07
    assert sched.key_of(sched.last_slot("monitor", T("2026-12-01T05:06"))) == "2026-12-01T04:07Z"
    assert sched.key_of(sched.last_slot("monitor", T("2026-12-01T00:03"))) == "2026-11-30T23:07Z"


def test_background_kst_0837_1437_2037():
    # KST 08:37 = UTC 전날 23:37
    assert sched.key_of(sched.last_slot("background", T("2026-11-30T23:40"))) == "2026-11-30T23:37Z"
    assert sched.key_of(sched.last_slot("background", T("2026-12-01T05:36"))) == "2026-11-30T23:37Z"
    assert sched.key_of(sched.last_slot("background", T("2026-12-01T05:37"))) == "2026-12-01T05:37Z"
    assert sched.key_of(sched.last_slot("background", T("2026-12-01T11:37"))) == "2026-12-01T11:37Z"
    assert sched.key_of(sched.last_slot("background", T("2026-12-01T23:36"))) == "2026-12-01T11:37Z"
    for h in (23, 5, 11):
        kst = (dt.datetime(2026, 12, 1, h, 37, tzinfo=UTC) + dt.timedelta(hours=9))
        assert (kst.hour, kst.minute) in {(8, 37), (14, 37), (20, 37)}


def test_existing_jobs_unchanged():
    now = T("2026-12-01T10:44")
    assert sched.key_of(sched.last_slot("firms", now)) == "2026-12-01T10:30Z"
    assert sched.key_of(sched.last_slot("calendar", now)) == "2026-12-01T09:10Z"
    assert sched.key_of(sched.last_slot("watchdog", now)) == "2026-12-01T06:23Z"
    # 2026-12-01 = 화요일 → 직전 일요일 11/29 11:00
    assert sched.key_of(sched.last_slot("summary", now)) == "2026-11-29T11:00Z"


def test_verdict_stamp_semantics():
    now = T("2026-12-01T05:30")
    assert sched.verdict("monitor", "", now) == ("2026-12-01T05:07Z", 2)          # 첫 실행 = 기록만
    assert sched.verdict("monitor", "2026-12-01T04:07Z", now) == ("2026-12-01T05:07Z", 0)
    assert sched.verdict("monitor", "2026-12-01T05:07Z", now) == ("2026-12-01T05:07Z", 1)
    # 잠들어 여러 회차를 지나쳐도 깨어난 틱에 마지막 회차 하나만
    assert sched.verdict("monitor", "2026-11-30T20:07Z", now) == ("2026-12-01T05:07Z", 0)
    assert sched.verdict("firms", "", now)[1] == 0                                # firms 는 첫 실행도 돈다
    assert sched.verdict("nope", "", now) == ("", 3)


def test_cli_with_jis_now(tmp_path):
    stamp = tmp_path / "monitor.stamp"
    stamp.write_text("2026-12-01T04:07Z\n")
    env = {**os.environ, "JIS_NOW": "2026-12-01T05:08Z"}
    r = subprocess.run([sys.executable, str(SCHED), "monitor", str(stamp)], capture_output=True, text=True, env=env)
    assert (r.returncode, r.stdout.strip()) == (0, "2026-12-01T05:07Z")
    stamp.write_text("2026-12-01T05:07Z")
    r = subprocess.run([sys.executable, str(SCHED), "monitor", str(stamp)], capture_output=True, text=True, env=env)
    assert r.returncode == 1


def _sh_array(name):
    s = RUN_SH.read_text()
    m = re.search(name + r"=\(([^)]*)\)", s, re.S)
    return set(m.group(1).split())


def _prompt_git_add(prompt):
    s = (ROOT / "prompts" / prompt).read_text()
    line = next(l for l in s.splitlines() if "git add state/" in l)
    return set(re.findall(r"(?:state|data)/[\w.]+", line))


def test_owned_files_match_prompts():
    # run.sh 가 대신 커밋하는 소유 파일 = 지시문이 커밋하던 파일(README 「루틴과 파일 소유」)
    assert _sh_array("MONITOR_OWNED") == _prompt_git_add("monitor.md")
    assert _sh_array("BACKGROUND_OWNED") == _prompt_git_add("background.md")
    assert not (_sh_array("MONITOR_OWNED") & _sh_array("BACKGROUND_OWNED"))


def test_run_sh_wiring():
    s = RUN_SH.read_text()
    assert "for job in firms calendar watchdog summary monitor background; do" in s
    assert '"${JIS_LOCAL_CLAUDE:-0}" != 1' in s                      # 기본 off
    assert 'CLAUDE_CFG="${JIS_CLAUDE_CONFIG_DIR:-$HOME/.claude-platform}"' in s
    assert "unset CLAUDE_CODE_OAUTH_TOKEN" in s and "-u ANTHROPIC_API_KEY" in s and "-u JIS_CLAUDE_OAUTH_TOKEN" in s
    assert 'export CLAUDE_CODE_OAUTH_TOKEN="$JIS_CLAUDE_OAUTH_TOKEN"' in s      # 토큰은 env 로만(인자 노출 금지)
    assert 'CLAUDE_TOKEN_FILE="$HOME/.config/impactflow/claude_oauth_token.platform"' in s   # impactflow-agents 와 같은 파일
    assert '"$CLAUDE_BIN" -p "$prompt"' in s and "$CLAUDE_TOKEN_FILE\"" not in s.split('"$CLAUDE_BIN" -p')[1].split("\n")[0]
    assert ">/dev/null" not in s.split("run_claude_job() {")[1].split("\n}\n")[0]   # 출력 캡처(한도 감지)
    r = subprocess.run(["bash", "-n", str(RUN_SH)], capture_output=True, text=True)
    assert r.returncode == 0, r.stderr


def _auth_label(env_extra, tmp_path, token_file_content=None, mode=0o600):
    """run.sh 의 토큰 파일 결정부 + claude_auth_label 만 떼어 돌린다(run.sh 전체는 잠금·로그·클론을 건드린다)."""
    s = RUN_SH.read_text()
    pick = s[s.index('if [ -n "${JIS_CLAUDE_TOKEN_FILE:-}" ]'):s.index("CLAUDE_MODEL=")]
    fn = s[s.index("claude_auth_label() {"):s.index("claude_held() {")]
    home = tmp_path / "home"
    (home / ".config/impactflow").mkdir(parents=True, exist_ok=True)
    if token_file_content is not None:
        f = home / ".config/impactflow/claude_oauth_token.platform"
        f.write_text(token_file_content)
        f.chmod(mode)
    env = {"HOME": str(home), "PATH": "/usr/bin:/bin", **env_extra}
    r = subprocess.run(["bash", "-c", pick + fn + 'claude_auth_label; printf "%s\\n" "$CLAUDE_TOKEN_FILE"'],
                       capture_output=True, text=True, env=env)
    assert r.returncode == 0, r.stderr
    label, path = r.stdout.splitlines()
    return label, path


def test_claude_auth_token_file_shared(tmp_path):
    # 기본 = impactflow-agents 와 같은 platform 토큰 파일이 이긴다(env 폴백보다 먼저)
    label, path = _auth_label({"JIS_CLAUDE_OAUTH_TOKEN": "sk-ant-oat01-ENV"}, tmp_path, "sk-ant-oat01-FILE\n")
    assert label == "token_file" and path.endswith("/.config/impactflow/claude_oauth_token.platform")
    # 파일 없음 → env 폴백 → 둘 다 없음 → 키체인 로그인
    assert _auth_label({"JIS_CLAUDE_OAUTH_TOKEN": "sk-ant-oat01-ENV"}, tmp_path / "b")[0] == "env_token"
    assert _auth_label({}, tmp_path / "c")[0] == "config_dir"
    # 빈 파일은 토큰이 아니다
    assert _auth_label({}, tmp_path / "d", "")[0] == "config_dir"


def test_claude_auth_other_dir_never_loads_platform_token(tmp_path):
    # 디렉터리를 바꾸면(다른 계정) platform 파일을 싣지 않는다 — 지정한 파일만
    label, path = _auth_label({"JIS_CLAUDE_CONFIG_DIR": str(tmp_path / "other")}, tmp_path, "sk-ant-oat01-FILE\n")
    assert label == "config_dir" and path == ""
    other = tmp_path / "other.tok"
    other.write_text("sk-ant-oat01-OTHER")
    label, path = _auth_label({"JIS_CLAUDE_CONFIG_DIR": str(tmp_path / "other"), "JIS_CLAUDE_TOKEN_FILE": str(other)},
                              tmp_path / "e")
    assert label == "token_file" and path == str(other)


def test_claude_token_passed_via_env_only():
    s = RUN_SH.read_text()
    body = s.split("run_claude_job() {")[1].split("\n}\n")[0]
    assert "tr -d '[:space:]' < \"$CLAUDE_TOKEN_FILE\"" in body           # 파일 → 서브셸 env
    assert 'stat -f %Lp "$CLAUDE_TOKEN_FILE"' in body and '-O "$CLAUDE_TOKEN_FILE"' in body   # 600·소유자 아니면 보류
    assert "auth=$auth" in body                                             # 로그엔 경로 라벨만
