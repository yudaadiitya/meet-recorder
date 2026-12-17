"""The calendar for the window's schedule view: `meetworker agenda` → `<state>/agenda.json`.

Google and Lark events for a range of days, merged (a meeting in both calendars appears once). Read-only; a calendar
that fails is skipped and named in `errors`, so the view still shows the other one.
"""

import json
import os
import subprocess
from datetime import datetime, timedelta
from pathlib import Path
from typing import Callable

from meetworker.calendar_context import _apple, _google, _lark, _same_meeting
from meetworker.config import Config

Run = Callable[..., subprocess.CompletedProcess]
FILENAME = "agenda.json"
SCHEMA = "meetrec.agenda.v1"


def build_agenda(cfg: Config, start: datetime, days: int, run: Run = subprocess.run) -> dict:
    end = start + timedelta(days=days)
    events, errors = [], []
    apple_events: list = []
    try:
        apple_events = _apple(cfg, start, end, run)
        events += apple_events
    except (OSError, ValueError, KeyError) as exc:
        errors.append(f"apple: {type(exc).__name__}")
    for name, source in (("google", _google), ("lark", _lark)):
        try:
            events += source(cfg, start, end, run)
        except FileNotFoundError:
            if cfg.edition == "full" or not apple_events:
                errors.append(f"{name}: FileNotFoundError")
        except (OSError, subprocess.SubprocessError, ValueError, KeyError) as exc:
            if cfg.edition == "full" or not apple_events:
                errors.append(f"{name}: {type(exc).__name__}")
    merged = []
    for event in sorted(events, key=lambda e: (e.start, e.source != "lark", e.source != "google")):
        if any(_same_meeting(event, kept) for kept in merged):
            continue
        merged.append(event)
    return {"schema": SCHEMA, "from": start.isoformat(), "to": end.isoformat(),
            "generated_at": datetime.now().astimezone().isoformat(timespec="seconds"), "errors": errors,
            "events": [{"title": e.title, "start": e.start.isoformat(), "end": e.end.isoformat(), "source": e.source,
                        "has_video": e.has_video} for e in merged if e.end > e.start]}


def write_agenda(state_dir: Path, record: dict) -> None:
    state_dir.mkdir(parents=True, exist_ok=True)
    path = state_dir / FILENAME
    tmp = path.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(record, ensure_ascii=False, indent=2), encoding="utf-8")
    os.replace(tmp, path)
