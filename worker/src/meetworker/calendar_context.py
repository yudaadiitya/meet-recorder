"""Meeting title + invitees from Google Calendar (`gws`) and Lark Calendar (`lark-cli --as user`).

Invitees are who was *invited*, not who attended. They are used for the Whisper prompt (correct
spelling of names), as an upper bound on the number of speakers, and in the transcript header.
Any CLI failure just means "no context" — transcription never depends on it.
"""

import json
import re
import subprocess
from dataclasses import dataclass
from datetime import datetime, timedelta
from typing import Callable

from meetworker.config import Config
from meetworker.larkstatus import lark_user_status

Run = Callable[..., subprocess.CompletedProcess]
APPLE_CALENDAR_FILENAME = "apple-calendar.json"
APPLE_CALENDAR_SCHEMA = "meetrec.apple_calendar.v1"


@dataclass(frozen=True)
class CalEvent:
    title: str
    start: datetime
    end: datetime
    source: str  # "google" | "lark"
    has_video: bool
    attendees: tuple[str, ...] | None = None  # None = not loaded yet (Lark)
    prompt_names: tuple[str, ...] = ()
    ref: str | None = None  # Lark event_id


@dataclass(frozen=True)
class MeetingContext:
    title: str
    attendees: tuple[str, ...]
    prompt_names: tuple[str, ...]
    source: str


def clean_name(name: str) -> str:
    """Lark display names carry a role title ("Budi - The Builder"); the person is just "Budi"."""
    return re.sub(r"\s+-\s+The\s.+$", "", name.strip()).strip()


def _json(stdout: str) -> dict:
    start = stdout.find("{")
    return json.loads(stdout[start:]) if start >= 0 else {}


def parse_google_events(data: dict) -> list[CalEvent]:
    events = []
    for item in data.get("items", []):
        start, end = item.get("start", {}).get("dateTime"), item.get("end", {}).get("dateTime")
        if not start or not end:
            continue  # all-day
        people = item.get("attendees", [])
        if any(p.get("self") and p.get("responseStatus") == "declined" for p in people):
            continue
        names, prompt = [], []
        for p in people:
            if p.get("self") or p.get("responseStatus") == "declined":
                continue
            display = clean_name(p.get("displayName") or "")
            names.append(display or p.get("email", "").split("@")[0])
            if display:
                prompt.append(display)
        events.append(CalEvent(item.get("summary", "").strip(), datetime.fromisoformat(start),
                               datetime.fromisoformat(end), "google", bool(item.get("hangoutLink")),
                               tuple(names), tuple(prompt)))
    return events


def parse_lark_agenda(data: dict) -> list[CalEvent]:
    events = []
    for item in data.get("data", []) or []:
        start = (item.get("start_time") or {}).get("datetime")
        end = (item.get("end_time") or {}).get("datetime")
        if not start or not end or item.get("self_rsvp_status") == "decline":
            continue
        events.append(CalEvent(item.get("summary", "").strip(), datetime.fromisoformat(start),
                               datetime.fromisoformat(end), "lark", bool((item.get("vchat") or {}).get("meeting_url")),
                               ref=item.get("event_id")))
    return events


def parse_lark_attendees(data: dict, self_id: str | None) -> tuple[str, ...]:
    items = (data.get("data") or {}).get("items") or []
    return tuple(clean_name(a["display_name"]) for a in items
                 if a.get("type") == "user" and a.get("display_name") and a.get("user_id") != self_id
                 and a.get("rsvp_status") != "decline")


def pick_event(events: list[CalEvent], started: datetime, ended: datetime, app: str) -> CalEvent | None:
    """Most overlap with the recording wins; the app's own calendar wins near-ties (≤60 s)."""
    preferred = "lark" if app == "lark" else "google"

    def score(e: CalEvent) -> float:
        overlap = (min(e.end, ended) - max(e.start, started)).total_seconds()
        return overlap + (60 if e.source == preferred else 0) + (1 if e.has_video else 0)

    overlapping = [e for e in events if e.start < ended and e.end > started]
    return max(overlapping, key=score, default=None)


def parse_apple_events(data: dict) -> list[CalEvent]:
    """Parse `<state_dir>/apple-calendar.json` written by macOS EventKit in the Swift app."""
    if not isinstance(data, dict) or data.get("schema") != APPLE_CALENDAR_SCHEMA:
        return []
    events = []
    for item in data.get("events") or []:
        if not isinstance(item, dict):
            continue
        start, end = item.get("start"), item.get("end")
        if not start or not end:
            continue
        try:
            start_dt, end_dt = datetime.fromisoformat(str(start)), datetime.fromisoformat(str(end))
        except ValueError:
            continue
        if end_dt <= start_dt:
            continue
        attendees = tuple(clean_name(str(a)) for a in (item.get("attendees") or []) if str(a).strip())
        prompt_names = tuple(clean_name(str(a)) for a in (item.get("prompt_names") or attendees) if str(a).strip())
        events.append(CalEvent(
            str(item.get("title") or "").strip(),
            start_dt,
            end_dt,
            "apple",
            bool(item.get("has_video")),
            attendees,
            prompt_names,
        ))
    return events


def _apple(cfg: Config, lo: datetime, hi: datetime, run: Run) -> list[CalEvent]:
    path = cfg.state_dir / APPLE_CALENDAR_FILENAME
    if not path.is_file():
        return []
    data = json.loads(path.read_text(encoding="utf-8"))
    return [e for e in parse_apple_events(data) if e.start < hi and e.end > lo]


def _google(cfg: Config, lo: datetime, hi: datetime, run: Run) -> list[CalEvent]:
    params = {"calendarId": "primary", "timeMin": lo.isoformat(), "timeMax": hi.isoformat(),
              "singleEvents": True, "orderBy": "startTime"}
    out = run([cfg.gws_bin, "calendar", "events", "list", "--params", json.dumps(params)],
              capture_output=True, text=True, timeout=60)
    return parse_google_events(_json(out.stdout))


def _lark(cfg: Config, lo: datetime, hi: datetime, run: Run) -> list[CalEvent]:
    out = run([cfg.lark_bin, "calendar", "+agenda", "--as", "user", "--start", lo.isoformat(), "--end", hi.isoformat()],
              capture_output=True, text=True, timeout=60)
    return parse_lark_agenda(_json(out.stdout))


def _lark_attendees(cfg: Config, event_id: str, run: Run) -> tuple[str, ...]:
    me = lark_user_status(_json(run([cfg.lark_bin, "auth", "status"], capture_output=True, text=True, timeout=30).stdout))
    ids = [event_id]
    series = re.fullmatch(r"(.+)_(\d+)", event_id)
    if series and series.group(2) != "0":
        ids.append(f"{series.group(1)}_0")   # an occurrence of a recurring event: guests live on the series
    for candidate in ids:
        params = {"calendar_id": "primary", "event_id": candidate, "page_size": 100}
        out = run([cfg.lark_bin, "calendar", "event.attendees", "list", "--as", "user", "--params", json.dumps(params)],
                  capture_output=True, text=True, timeout=60)
        names = parse_lark_attendees(_json(out.stdout), me.get("userOpenId"))
        if names:
            return names
    return ()


def fetch_context(cfg: Config, started: datetime, ended: datetime | None, app: str,
                  run: Run = subprocess.run) -> MeetingContext | None:
    ended = ended or started + timedelta(minutes=1)
    lo, hi = started - timedelta(hours=3), ended + timedelta(hours=1)
    events: list[CalEvent] = []
    for source in (_apple, _google, _lark):
        try:
            events += source(cfg, lo, hi, run)
        except (OSError, subprocess.SubprocessError, ValueError, KeyError):
            continue
    best = pick_event(events, started, ended, app)
    if not best:
        return None
    # A meeting organised in Lark is synced to Google with only the organiser and me (and the reverse can
    # happen): the same meeting appears in both calendars, so use the fullest guest list among the copies.
    copies = [best] + [e for e in events if e is not best and _same_meeting(e, best)]
    lists = [_guests(cfg, e, run) for e in copies]
    attendees, prompt_names = max(lists, key=lambda pair: len(pair[0]))
    return MeetingContext(best.title, attendees, prompt_names, best.source)


def _same_meeting(a: CalEvent, b: CalEvent) -> bool:
    return (a.title.casefold() == b.title.casefold() and a.start < b.end and b.start < a.end)


def _guests(cfg: Config, event: CalEvent, run: Run) -> tuple[tuple[str, ...], tuple[str, ...]]:
    attendees, prompt_names = event.attendees, event.prompt_names
    if attendees is None and event.ref:
        try:
            attendees = prompt_names = _lark_attendees(cfg, event.ref, run)
        except (OSError, subprocess.SubprocessError, ValueError, KeyError):
            attendees = ()
    return attendees or (), prompt_names or ()
