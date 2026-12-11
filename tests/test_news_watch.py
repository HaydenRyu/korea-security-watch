import json
import sys
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import news_watch as m  # noqa: E402

CFG = json.loads((ROOT / "data" / "news_watch.json").read_text())
KW = json.loads((ROOT / "data" / "news_keywords.json").read_text())
NOW = datetime(2026, 12, 9, 5, 30, tzinfo=timezone.utc)  # :30 — 정기 회차 구간 밖


def cl(cid, groups, indep, last="2026-12-09T05:20:00+00:00", links=None):
    links = links or [cid]
    return {"id": cid, "groups": groups, "independent": indep, "last": last,
            "articles": [{"link": x} for x in links]}


def doc(*cs):
    return {"status": "ok", "clusters": list(cs)}


class Resp:
    def __init__(self, status): self.status = status
    def __enter__(self): return self
    def __exit__(self, *a): return False


def opener_ok(calls):
    def f(req, timeout):
        calls.append(json.loads(req.data))
        return Resp(200)
    return f


def test_config_groups_exist_in_keywords():
    ids = {g["id"] for g in KW["groups"]}
    assert set(CFG["hot_groups"]) <= ids
    assert set(CFG["min_independent_by_group"]) <= ids


def test_first_run_seeds_without_firing():
    st, calls = {}, []
    rec = m.step(doc(cl("a", ["alert"], ["연합"])), st, CFG, {"url": "https://u.example/fire", "token": "t"}, NOW, opener_ok(calls))
    assert rec["decision"] == "seed" and calls == [] and st["seen_links"] == ["a"]


def test_fire_on_single_outlet_alert_but_not_weak_group():
    st = {"seeded": True, "seen_links": []}
    calls = []
    rec = m.step(doc(cl("a", ["alert"], ["연합"]), cl("b", ["summit"], ["연합", "SBS"])), st, CFG,
                 {"url": "https://u.example/fire", "token": "t"}, NOW, opener_ok(calls))
    assert rec["decision"] == "fired" and len(calls) == 1
    assert [h["groups"] for h in rec["hits"]] == [["alert"]]
    assert "a" in st["fired_clusters"] and "b" not in st["fired_clusters"]


def test_hot_group_needs_two_independent():
    st = {"seeded": True, "seen_links": []}
    assert m.step(doc(cl("a", ["border"], ["연합"])), dict(st), CFG, None, NOW)["decision"] == "none"
    assert m.step(doc(cl("a", ["border"], ["연합", "세계"])), dict(st), CFG, None, NOW)["decision"] == "dry"


def test_seen_and_stale_clusters_do_not_fire():
    st = {"seeded": True, "seen_links": ["a"]}
    assert m.step(doc(cl("a", ["alert"], ["연합"])), st, CFG, None, NOW)["decision"] == "none"
    st = {"seeded": True, "seen_links": []}
    old = cl("a", ["alert"], ["연합"], last="2026-12-09T01:00:00+00:00")
    assert m.step(doc(old), st, CFG, None, NOW)["decision"] == "none"


def test_cluster_growth_with_new_article_fires_once():
    st = {"seeded": True, "seen_links": ["a"]}
    d = doc(cl("a", ["border"], ["연합", "세계"], links=["a", "a2"]))
    assert m.step(d, st, CFG, None, NOW)["decision"] == "dry"
    # 같은 묶음에 또 기사가 붙어도 다시 부르지 않는다
    d2 = doc(cl("a", ["border"], ["연합", "세계", "SBS"], links=["a", "a2", "a3"]))
    later = NOW.replace(minute=55)
    assert m.step(d2, st, CFG, None, later)["decision"] == "none"


def test_hourly_window_hands_over_to_regular_run():
    st = {"seeded": True, "seen_links": []}
    at = NOW.replace(minute=3)
    rec = m.step(doc(cl("a", ["alert"], ["연합"])), st, CFG, None, at)
    assert rec["decision"] == "hold:hourly_soon" and st["seen_links"] == ["a"]  # 정기 회차 몫 — 다시 부르지 않는다


def test_cooldown_holds_then_fires_when_released():
    st = {"seeded": True, "seen_links": [], "fires": ["2026-12-09T05:20:00+00:00"]}
    rec = m.step(doc(cl("b", ["alert"], ["연합"])), st, CFG, None, NOW)
    assert rec["decision"] == "hold:cooldown" and st["seen_links"] == []  # 보류분은 본 것으로 넘기지 않는다
    rec = m.step(doc(cl("b", ["alert"], ["연합"])), st, CFG, None, NOW.replace(minute=45))
    assert rec["decision"] == "dry"


def test_daily_cap_kst():
    fires = [f"2026-12-09T0{h}:15:00+00:00" for h in range(0, 5)] + ["2026-12-08T16:00:00+00:00",
                                                                     "2026-12-08T17:00:00+00:00", "2026-12-08T18:00:00+00:00"]
    st = {"seeded": True, "seen_links": [], "fires": fires}  # KST 12/9 기준 8회(12/8 16:00Z = 12/9 01:00 KST)
    assert m.step(doc(cl("b", ["alert"], ["연합"])), st, CFG, None, NOW)["decision"] == "hold:daily_cap"
    st["fires"] = fires[:5] + ["2026-12-08T14:00:00+00:00"]  # 12/8 23:00 KST 는 전날
    assert m.step(doc(cl("c", ["alert"], ["연합"])), st, CFG, None, NOW)["decision"] == "dry"


def test_fire_failure_keeps_candidate_for_retry():
    st = {"seeded": True, "seen_links": []}

    def boom(req, timeout):
        raise OSError("down")
    rec = m.step(doc(cl("a", ["alert"], ["연합"])), st, CFG, {"url": "https://u.example/fire", "token": "t"}, NOW, boom)
    assert rec["decision"] == "fire_failed" and st.get("fires", []) == [] and st["seen_links"] == []


def test_fire_request_shape_has_no_titles():
    calls = []
    st = {"seeded": True, "seen_links": []}
    c = cl("https://x/1", ["alert"], ["연합"])
    c["title"] = "비밀 제목"
    m.step(doc(c), st, CFG, {"url": "https://u.example/fire", "token": "t"}, NOW, opener_ok(calls))
    assert "비밀 제목" not in calls[0]["text"] and "monitor.md" in calls[0]["text"]


def test_followup_after_fire_needs_two_outlets():
    st = {"seeded": True, "seen_links": []}
    assert m.step(doc(cl("a", ["alert", "fire"], ["연합", "세계"])), st, CFG, None, NOW)["decision"] == "dry"
    assert st["fired_groups"].keys() == {"alert", "fire"}
    later = NOW.replace(minute=55)  # 간격 20분 지난 뒤
    # 같은 그룹 후속 기사 1곳 → 부르지 않는다
    d = doc(cl("a", ["alert", "fire"], ["연합", "세계"]), cl("b", ["fire"], ["SBS"], last="2026-12-09T05:50:00+00:00"))
    assert m.step(d, st, CFG, None, later)["decision"] == "none"
    # 2곳이 되면 부른다
    d = doc(cl("b", ["fire"], ["SBS", "동아"], last="2026-12-09T05:50:00+00:00", links=["b", "b2"]))
    assert m.step(d, st, CFG, None, later.replace(minute=57))["decision"] == "dry"


def test_followup_window_expires_and_other_groups_unaffected():
    st = {"seeded": True, "seen_links": [], "fired_groups": {"alert": "2026-12-08T22:00:00+00:00"}}  # 7.5시간 전
    assert m.step(doc(cl("x", ["alert"], ["연합"])), st, CFG, None, NOW)["decision"] == "dry"
    st = {"seeded": True, "seen_links": [], "fired_groups": {"fire": "2026-12-09T05:00:00+00:00"}}
    assert m.step(doc(cl("y", ["alert"], ["연합"])), st, CFG, None, NOW)["decision"] == "dry"  # 다른 그룹 = 새 사건


def test_launch_needs_two_outlets_not_one():
    # 12/10~11 실측: 발사(fire) 매체 1곳 호출 4회가 판정을 한 번도 바꾸지 못했다 → hot 하한 2곳
    st = {"seeded": True, "seen_links": []}
    assert m.step(doc(cl("a", ["fire"], ["연합"])), dict(st), CFG, None, NOW)["decision"] == "none"
    assert m.step(doc(cl("a", ["fire"], ["연합", "세계"])), dict(st), CFG, None, NOW)["decision"] == "dry"
