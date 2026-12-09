"""국내 언론 새 기사 감시 → 문턱을 넘으면 매시간 감시 루틴을 즉시 한 번 더 부른다.

  python3 scripts/news_watch.py            # launchd kr.jis.news-watch(한국 IP 맥, 2분 주기)가 부른다
  python3 scripts/news_watch.py --status   # 오늘(KST) 호출·보류 집계만 출력

- 판정은 하지 않는다. 판정은 루틴이 prompts/monitor.md 절차 그대로 한다(부름을 받은 회차도 정기 회차와 같다).
- 수집은 scripts/news_kr.py 의 collect 를 그대로 쓴다(매체·키워드·묶음 규칙 정본 공유, 사본 없음).
  결과(제목·링크 포함)는 레포 밖 상태 폴더에만 둔다 — 채택 매체 RSS 는 개인 구독 한정이라 레포에 올리지 않는다.
- 문턱·간격·하루 상한 정본 = data/news_watch.json. 첫 실행은 지금 있는 기사를 「본 것」으로만 적고 부르지 않는다.
- 부르는 곳 = ~/.config/ksw/routine_fire(JSON {"url", "token"[, "headers"]}, 권한 600). 루틴 페이지의 API 트리거가
  보여 주는 URL·토큰을 그대로 넣는다. 파일이 없으면 dry 모드 — 부를 뻔한 것까지 똑같이 기록하고(간격·상한도 똑같이 쓴다)
  실제로는 부르지 않는다.
- 기록 = 상태 폴더 news_watch.jsonl(회차마다 한 줄: 새 기사 수·문턱 넘은 묶음·결정·사유). 제목은 적지 않는다.
- rc: 0 정상 · 3 수집 일부 실패 또는 호출 실패(다음 회차가 다시 시도한다).
"""
from __future__ import annotations

import json
import os
import sys
import urllib.request
from datetime import datetime, timedelta, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import news_kr  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
CONFIG = ROOT / "data" / "news_watch.json"
STATE_DIR = Path(os.environ.get("KSW_STATE_DIR") or Path.home() / "Library" / "Application Support" / "ksw")
FIRE_CONF = Path(os.environ.get("KSW_ROUTINE_FIRE") or Path.home() / ".config" / "ksw" / "routine_fire")
KST = timezone(timedelta(hours=9))
FIRE_HEADERS = {"anthropic-version": "2023-06-01", "anthropic-beta": "experimental-cc-routine-2026-04-01",
                "content-type": "application/json"}
KEEP_H = news_kr.WINDOW_H


def _iso(t: datetime) -> str:
    return t.isoformat(timespec="seconds")


def _parse(s: str) -> datetime | None:
    try:
        t = datetime.fromisoformat(s)
    except (TypeError, ValueError):
        return None
    return t if t.tzinfo else t.replace(tzinfo=timezone.utc)


def load_json(p: Path, default):
    try:
        return json.loads(p.read_text())
    except (OSError, ValueError):
        return default


def need(c: dict, cfg: dict, recent: set[str] | None = None) -> int:
    """이 묶음이 부르려면 필요한 독립 매체 수 — 그룹별 하한 중 가장 낮은 값.
    recent = 최근 followup_h 안에 부른 그룹. 묶음의 그룹이 전부 그 안이면(같은 사건의 후속 기사일 공산) 하한을
    followup_min_independent 이상으로 올린다 — 후속 기사가 하루 상한을 먹지 않게."""
    by = cfg.get("min_independent_by_group", {})
    hot = set(cfg.get("hot_groups", []))
    n = cfg.get("min_independent_any", 3)
    for g in c.get("groups", []):
        if g in by:
            n = min(n, by[g])
        elif g in hot:
            n = min(n, cfg.get("min_independent_hot", 2))
    groups = set(c.get("groups", []))
    if recent and groups and groups <= recent:
        n = max(n, cfg.get("followup_min_independent", 2))
    return n


def recent_groups(state: dict, cfg: dict, now: datetime) -> set[str]:
    cut = now - timedelta(hours=cfg.get("followup_h", 6))
    return {g for g, s in state.get("fired_groups", {}).items() if (t := _parse(s)) and t >= cut}


def candidates(doc: dict, state: dict, cfg: dict, now: datetime) -> list[dict]:
    """새 기사가 들어온 묶음 중 문턱을 넘고, 최근이며, 아직 부른 적 없는 것."""
    seen = set(state.get("seen_links", []))
    fired = state.get("fired_clusters", {})
    fresh = now - timedelta(hours=cfg.get("fresh_h", 3))
    recent = recent_groups(state, cfg, now)
    out = []
    for c in doc.get("clusters", []):
        links = {a["link"] for a in c.get("articles", []) if a.get("link")}
        if not links - seen or c.get("id") in fired:
            continue
        last = _parse(c.get("last", ""))
        if last is None or last < fresh:
            continue
        if len(c.get("independent", [])) >= need(c, cfg, recent):
            out.append(c)
    return out


def gate(state: dict, cfg: dict, now: datetime) -> str | None:
    """부르지 않을 사유(없으면 None). 정기 회차 직전·간격·하루 상한."""
    lo, hi = cfg.get("skip_minutes", [0, 10])
    if lo <= now.minute < hi:
        return "hourly_soon"
    fires = [t for t in (_parse(s) for s in state.get("fires", [])) if t]
    if fires and now - max(fires) < timedelta(minutes=cfg.get("cooldown_min", 20)):
        return "cooldown"
    today = now.astimezone(KST).date()
    if sum(1 for t in fires if t.astimezone(KST).date() == today) >= cfg.get("daily_cap", 8):
        return "daily_cap"
    return None


def summary_text(cands: list[dict]) -> str:
    parts = [f"{'/'.join(c.get('groups', []))}(독립 {len(c.get('independent', []))}곳)" for c in cands[:5]]
    return ("국내 언론 새 기사 감지로 앞당긴 회차다. 정기 회차와 똑같이 prompts/monitor.md 절차 전부를 수행한다. "
            f"감지 묶음 {len(cands)}건: {', '.join(parts)}. 감지는 후보일 뿐 판정이 아니다.")


def fire(conf: dict, text: str, opener=urllib.request.urlopen) -> tuple[bool, str]:
    headers = {**FIRE_HEADERS, **conf.get("headers", {}), "authorization": f"Bearer {conf['token']}"}
    try:
        req = urllib.request.Request(conf["url"], data=json.dumps({"text": text}).encode(), headers=headers, method="POST")
        with opener(req, timeout=30) as r:
            return 200 <= r.status < 300, f"http {r.status}"
    except Exception as e:  # noqa: BLE001 — 실패는 기록하고 다음 회차가 다시 시도한다
        return False, f"{type(e).__name__}: {e}"[:200]


def step(doc: dict, state: dict, cfg: dict, conf: dict | None, now: datetime, opener=urllib.request.urlopen) -> dict:
    """한 회차. state 를 제자리에서 갱신하고 기록 한 줄을 돌려준다."""
    links = {a["link"] for c in doc.get("clusters", []) for a in c.get("articles", []) if a.get("link")}
    rec = {"at": _iso(now), "status": doc.get("status"), "clusters": len(doc.get("clusters", [])),
           "new_links": len(links - set(state.get("seen_links", [])))}
    if not state.get("seeded"):
        rec["decision"] = "seed"
    else:
        cands = candidates(doc, state, cfg, now)
        rec["hits"] = [{"groups": c.get("groups", []), "independent": len(c.get("independent", []))} for c in cands]
        if not cands:
            rec["decision"] = "none"
        elif (why := gate(state, cfg, now)):
            rec["decision"] = f"hold:{why}"  # 묶음은 부른 것으로 적지 않는다 — 보류가 풀린 뒤 아직 새로우면 부른다
        else:
            if conf:
                ok, detail = fire(conf, summary_text(cands), opener)
                rec["decision"], rec["detail"] = ("fired" if ok else "fire_failed"), detail
            else:
                ok, rec["decision"] = True, "dry"
            if ok:
                state.setdefault("fires", []).append(_iso(now))
                for c in cands:
                    state.setdefault("fired_clusters", {})[c["id"]] = _iso(now)
                    for g in c.get("groups", []):
                        state.setdefault("fired_groups", {})[g] = _iso(now)
    # 본 기사 = 지금 창에 있는 기사 전부(창 밖으로 밀려난 것은 잊는다). 단 보류된 묶음의 새 기사는 「본 것」으로 넘기면
    # 다음 회차에 후보가 못 되므로, 부르지 못한 후보 묶음의 링크는 남겨 두지 않는다.
    # hourly_soon 보류는 곧 도는 정기 회차가 같은 기사를 보므로 「본 것」으로 넘긴다.
    held = set()
    if rec.get("decision") in ("hold:cooldown", "hold:daily_cap", "fire_failed"):
        held = {a["link"] for c in candidates(doc, state, cfg, now) for a in c.get("articles", []) if a.get("link")}
    state["seen_links"] = sorted(links - held)
    state["seeded"] = True
    cut = now - timedelta(hours=KEEP_H)
    state["fires"] = [s for s in state.get("fires", []) if (t := _parse(s)) and t >= cut]
    state["fired_clusters"] = {k: v for k, v in state.get("fired_clusters", {}).items() if (t := _parse(v)) and t >= cut}
    state["fired_groups"] = {k: v for k, v in state.get("fired_groups", {}).items() if (t := _parse(v)) and t >= cut}
    return rec


def today_counts(log: Path, now: datetime) -> dict:
    day = now.astimezone(KST).date().isoformat()
    out: dict[str, int] = {}
    for line in (log.read_text().splitlines() if log.exists() else []):
        r = json.loads(line)
        t = _parse(r.get("at", ""))
        if t and t.astimezone(KST).date().isoformat() == day:
            k = r.get("decision", "?").split(":")[0] if r.get("decision", "").startswith("hold") else r.get("decision", "?")
            out[k] = out.get(k, 0) + 1
    return out


def main(argv: list[str] | None = None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    now = datetime.now(timezone.utc)
    log = STATE_DIR / "news_watch.jsonl"
    if "--status" in argv:
        print(json.dumps({"date_kst": now.astimezone(KST).date().isoformat(), **today_counts(log, now)}, ensure_ascii=False))
        return 0
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    news_p, state_p = STATE_DIR / "news_watch.local.json", STATE_DIR / "news_watch_state.json"
    prev = load_json(news_p, {})
    try:
        feeds = news_kr.load_feeds(json.loads(news_kr.SOURCES.read_text()))
        doc = news_kr.collect(feeds, json.loads(news_kr.KEYWORDS.read_text()), prev, now)
    except Exception as e:  # noqa: BLE001 — 정본 파일 손상: 이번 회차는 부르지 않는다
        print(f"news_watch: 수집 불가 {type(e).__name__}: {e}"[:300])
        return 3
    news_p.write_text(json.dumps(doc, ensure_ascii=False) + "\n")
    state = load_json(state_p, {})
    conf = load_json(FIRE_CONF, None) if FIRE_CONF.exists() else None
    if conf is not None and not (conf.get("url") and conf.get("token")):
        print("news_watch: routine_fire 에 url·token 이 없다 → dry")
        conf = None
    rec = step(doc, state, load_json(CONFIG, {}), conf, now)
    state_p.write_text(json.dumps(state, ensure_ascii=False) + "\n")
    with log.open("a") as f:
        f.write(json.dumps(rec, ensure_ascii=False) + "\n")
    print(f"news_watch: {rec['decision']} · 새 기사 {rec['new_links']} · 후보 {len(rec.get('hits', []))} · 수집 {rec['status']}"
          + (f" · {rec['detail']}" if rec.get("detail") else ""))
    return 3 if rec["decision"] == "fire_failed" or doc.get("status") != "ok" else 0


if __name__ == "__main__":
    sys.exit(main())
