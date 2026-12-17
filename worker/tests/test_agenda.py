import subprocess
from datetime import datetime, timezone

from meetworker import agenda
from meetworker.calendar_context import CalEvent

T = lambda h, m=0: datetime(2026, 10, 19, h, m, tzinfo=timezone.utc)


def test_agenda_merges_both_calendars_and_survives_one_failing(cfg, monkeypatch):
    google = [CalEvent("Sprint Review", T(3), T(3, 30), "google", True), CalEvent("Daily", T(2), T(2, 15), "google", True)]
    lark = [CalEvent("sprint review", T(3), T(3, 30), "lark", True)]
    monkeypatch.setattr(agenda, "_google", lambda *a: google)
    monkeypatch.setattr(agenda, "_lark", lambda *a: lark)
    rec = agenda.build_agenda(cfg, T(0), 7)
    assert [(e["title"], e["source"]) for e in rec["events"]] == [("Daily", "google"), ("sprint review", "lark")]

    def broken(*a):
        raise subprocess.TimeoutExpired("lark-cli", 60)

    monkeypatch.setattr(agenda, "_lark", broken)
    rec = agenda.build_agenda(cfg, T(0), 7)
    assert len(rec["events"]) == 2 and rec["errors"] == ["lark: TimeoutExpired"]
