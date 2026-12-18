"""run.sh 일정 판정 — 이번 틱에 잡이 돌 차례인가(「마지막 예정 시각 ≤ 지금」 vs 기록 stamp).

    python3 ops/jis-mac/schedule.py <job> <stamp 파일>
      출력: 마지막 예정 시각 키(UTC, 2026-12-01T05:07Z)
      rc 0 = 돌 차례 · 1 = 이미 했다 · 2 = 첫 실행(기록만) · 3 = 모르는 잡

맥이 잠들어 지나친 회차는 깨어난 틱에서 한 번만 돈다(키가 마지막 예정 시각 하나라 밀린 회차를 쌓지 않는다).
처음 설치(기록 없음)에는 firms 를 뺀 잡을 돌리지 않고 지점만 기록한다(옛 알림 재발송·즉시 claude 회차 방지).
JIS_NOW(ISO 8601, 예 2026-12-01T05:08Z) 로 지금 시각을 바꿀 수 있다 — 회귀 테스트용.
"""
from __future__ import annotations

import datetime as dt
import os
import pathlib
import sys

UTC = dt.timezone.utc

# job → (UTC 시 집합, 분, 요일 또는 None). firms 는 15분 격자라 따로.
SCHEDULE = {
    "calendar": ({3, 9, 15, 21}, 10, None),
    "watchdog": ({0, 6, 12, 18}, 23, None),
    "summary": ({11}, 0, 6),                       # 일요일 11:00 UTC
    "monitor": (set(range(24)), 7, None),          # 매시 :07 (KST 도 같은 분)
    "background": ({23, 5, 11}, 37, None),         # KST 08:37·14:37·20:37
}
JOBS = ("firms", *SCHEDULE)


def now_utc() -> dt.datetime:
    raw = os.environ.get("JIS_NOW", "").strip()
    t = dt.datetime.fromisoformat(raw.replace("Z", "+00:00")) if raw else dt.datetime.now(UTC)
    if t.tzinfo is None:
        t = t.replace(tzinfo=UTC)
    return t.astimezone(UTC).replace(second=0, microsecond=0)


def last_slot(job: str, now: dt.datetime) -> dt.datetime | None:
    """job 의 마지막 예정 시각(≤ now). 모르는 잡이면 None."""
    if job == "firms":
        return now.replace(minute=now.minute // 15 * 15)
    if job not in SCHEDULE:
        return None
    hours, minute, weekday = SCHEDULE[job]
    t = now.replace(minute=minute)
    for _ in range(24 * 8):
        if t <= now and t.hour in hours and (weekday is None or t.weekday() == weekday):
            return t
        t -= dt.timedelta(hours=1)
    return None


def key_of(t: dt.datetime) -> str:
    return t.strftime("%Y-%m-%dT%H:%MZ")


def verdict(job: str, prev: str, now: dt.datetime) -> tuple[str, int]:
    """(키, rc) — rc 0 돌 차례 · 1 이미 했다 · 2 첫 실행(기록만) · 3 모르는 잡."""
    slot = last_slot(job, now)
    if slot is None:
        return "", 3
    k = key_of(slot)
    if not prev and job != "firms":
        return k, 2
    return k, (0 if prev != k else 1)


def main(argv: list[str]) -> int:
    job, stamp = argv[1], pathlib.Path(argv[2])
    prev = stamp.read_text().strip() if stamp.exists() else ""
    k, rc = verdict(job, prev, now_utc())
    if k:
        print(k)
    return rc


if __name__ == "__main__":
    sys.exit(main(sys.argv))
