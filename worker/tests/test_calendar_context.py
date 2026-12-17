import json
import subprocess
from datetime import datetime, timezone

from meetworker.calendar_context import (CalEvent, clean_name, MeetingContext, fetch_context, parse_google_events, parse_lark_agenda,
                                 parse_lark_attendees, pick_event)

UTC = timezone.utc
START = datetime(2026, 10, 1, 1, 57, 24, tzinfo=UTC)   # 08:57:24 WIB
END = datetime(2026, 10, 1, 2, 0, 25, tzinfo=UTC)

GOOGLE = {"items": [
    {"summary": "All day", "start": {"date": "2026-10-01"}, "end": {"date": "2026-10-02"}},
    {"summary": "Weekly - Apollo Team", "hangoutLink": "https://meet.google.com/x",
     "start": {"dateTime": "2026-10-01T08:30:00+07:00"}, "end": {"dateTime": "2026-10-01T09:30:00+07:00"},
     "attendees": [{"email": "alex@example.com.com", "self": True, "responseStatus": "accepted"},
                   {"email": "raka@x.com", "displayName": "Raka Putra", "responseStatus": "accepted"},
                   {"email": "budi@x.com", "responseStatus": "needsAction"},
                   {"email": "bob@x.com", "displayName": "Bob", "responseStatus": "declined"}]},
    {"summary": "Declined by me", "start": {"dateTime": "2026-10-01T08:50:00+07:00"},
     "end": {"dateTime": "2026-10-01T09:10:00+07:00"},
     "attendees": [{"email": "alex@example.com.com", "self": True, "responseStatus": "declined"}]},
]}

LARK_AGENDA = {"ok": True, "data": [
    {"event_id": "ev1_0", "summary": "Diskusi follow up", "vchat": {"meeting_url": "https://vc"},
     "start_time": {"datetime": "2026-10-01T09:00:00+07:00"}, "end_time": {"datetime": "2026-10-01T09:30:00+07:00"},
     "self_rsvp_status": "needs_action"},
]}

LARK_ATTENDEES = {"code": 0, "data": {"items": [
    {"type": "user", "display_name": "Nadia - The Horizon", "user_id": "ou_nadia", "rsvp_status": "accept"},
    {"type": "user", "display_name": "Alex Morgan", "user_id": "ou_me", "rsvp_status": "accept"},
    {"type": "user", "display_name": "Ricky", "user_id": "ou_ricky", "rsvp_status": "decline"},
]}}


def test_parse_google_skips_all_day_and_self_declined_and_names_attendees():
    events = parse_google_events(GOOGLE)
    assert [e.title for e in events] == ["Weekly - Apollo Team"]
    e = events[0]
    assert e.source == "google" and e.has_video
    assert e.attendees == ("Raka Putra", "budi")   # self and decliners dropped, email local-part fallback
    assert e.prompt_names == ("Raka Putra",)          # only real display names go into the Whisper prompt


def test_parse_lark_agenda_and_attendees():
    [e] = parse_lark_agenda(LARK_AGENDA)
    assert e.title == "Diskusi follow up" and e.source == "lark" and e.ref == "ev1_0" and e.attendees is None
    assert parse_lark_attendees(LARK_ATTENDEES, self_id="ou_me") == ("Nadia",)


def test_pick_event_prefers_overlap_then_app_source():
    google = parse_google_events(GOOGLE)[0]
    lark = parse_lark_agenda(LARK_AGENDA)[0]
    assert pick_event([lark, google], START, END, app="arc") is google      # 3 min vs 25 s overlap
    early = CalEvent("Lalu", datetime(2026, 10, 1, 0, 0, tzinfo=UTC), datetime(2026, 10, 1, 1, 0, tzinfo=UTC),
                     "google", False)
    assert pick_event([early], START, END, app="arc") is None


def test_pick_event_app_source_breaks_near_ties():
    g = CalEvent("G", START, END, "google", True)
    l = CalEvent("L", START, END, "lark", True)
    assert pick_event([g, l], START, END, app="lark") is l
    assert pick_event([g, l], START, END, app="arc") is g


class FakeRun:
    def __init__(self):
        self.calls = []

    def __call__(self, cmd, capture_output=True, text=True, timeout=None):
        self.calls.append(cmd)
        if cmd[0] == "gws":
            out = "Using keyring backend: keyring\n" + json.dumps(GOOGLE)
        elif cmd[1:3] == ["auth", "status"]:
            out = json.dumps({"userOpenId": "ou_me"})
        elif "+agenda" in cmd:
            out = json.dumps(LARK_AGENDA)
        else:
            out = json.dumps(LARK_ATTENDEES)
        return subprocess.CompletedProcess(cmd, 0, stdout=out, stderr="")


def test_fetch_context_merges_both_calendars_and_picks_best(cfg):
    ctx = fetch_context(cfg, START, END, app="arc", run=FakeRun())
    assert ctx == MeetingContext(title="Weekly - Apollo Team", attendees=("Raka Putra", "budi"),
                                 prompt_names=("Raka Putra",), source="google")


def test_fetch_context_survives_cli_failures(cfg):
    def broken(cmd, **kw):
        raise FileNotFoundError(cmd[0])
    assert fetch_context(cfg, START, END, app="arc", run=broken) is None


def test_fetch_context_loads_lark_attendees_for_lark_pick(cfg):
    run = FakeRun()
    ctx = fetch_context(cfg, datetime(2026, 10, 1, 2, 5, tzinfo=UTC), datetime(2026, 10, 1, 2, 25, tzinfo=UTC),
                        app="lark", run=run)
    assert ctx.title == "Diskusi follow up" and ctx.attendees == ("Nadia",)
    assert any("event.attendees" in c for c in run.calls)


RETRO_START = datetime(2026, 10, 5, 1, 37, 17, tzinfo=UTC)   # 08:37 WIB
RETRO_END = datetime(2026, 10, 5, 2, 51, 59, tzinfo=UTC)
# A meeting organised in Lark and synced to Google: the Google copy lists only the organiser (a relay address) and me.
RETRO_GOOGLE = {"items": [
    {"summary": "Biweekly Retrospective Apollo", "hangoutLink": "https://meet.google.com/x",
     "start": {"dateTime": "2026-10-05T08:30:00+07:00"}, "end": {"dateTime": "2026-10-05T10:00:00+07:00"},
     "attendees": [{"email": "alex@example.com.com", "self": True, "responseStatus": "needsAction"},
                   {"email": "noreply-abc@calendar.larksuite.com", "displayName": "nadia", "responseStatus": "accepted"}]}]}
RETRO_LARK = {"ok": True, "data": [
    {"event_id": "c17c_1791163800", "summary": "Biweekly Retrospective Apollo",
     "start_time": {"datetime": "2026-10-05T08:30:00+07:00"}, "end_time": {"datetime": "2026-10-05T10:00:00+07:00"},
     "self_rsvp_status": "needs_action"}]}
RETRO_GUESTS = ["Nadia - The Horizon", "Said", "Endang Maulana", "Raka - The Studio", "Wahyu",
                "Alex Morgan", "Cheryl - The Visualist", "Muhammad Vickramdani", "Ahmad Zaky"]


def test_meeting_synced_between_calendars_uses_the_fuller_guest_list(cfg):
    def run(cmd, capture_output=True, text=True, timeout=None):
        if cmd[0] == "gws":
            out = json.dumps(RETRO_GOOGLE)
        elif cmd[1:3] == ["auth", "status"]:
            out = json.dumps({"userOpenId": "ou_me"})
        elif "+agenda" in cmd:
            out = json.dumps(RETRO_LARK)
        elif json.loads(cmd[cmd.index("--params") + 1])["event_id"] != "c17c_0":
            # Lark knows a recurring meeting's guests under the series id (<id>_0), not under one occurrence's id.
            out = json.dumps({"ok": False, "error": {"code": 193001, "message": "event not found"}})
        else:
            out = json.dumps({"code": 0, "data": {"items": [
                {"type": "user", "display_name": n, "user_id": "ou_me" if "Alex" in n else f"ou_{i}", "rsvp_status": "accept"}
                for i, n in enumerate(RETRO_GUESTS)]}})
        return subprocess.CompletedProcess(cmd, 0, stdout=out, stderr="")

    ctx = fetch_context(cfg, RETRO_START, RETRO_END, app="arc", run=run)
    assert ctx.title == "Biweekly Retrospective Apollo"
    assert len(ctx.attendees) == 8 and "Said" in ctx.attendees and "Alex Morgan" not in ctx.attendees
    assert "Cheryl" in ctx.prompt_names and "Nadia" in ctx.attendees   # "- The Visualist" role suffixes are dropped


def test_role_suffixes_on_display_names_are_dropped():
    assert clean_name("Nadia - The Horizon") == "Nadia" and clean_name("Raka - The Studio") == "Raka"
    assert clean_name("Muhammad Vickramdani") == "Muhammad Vickramdani" and clean_name("  Said ") == "Said"
    assert clean_name("Anna-The Great Co") == "Anna-The Great Co"      # only " - The …" counts
