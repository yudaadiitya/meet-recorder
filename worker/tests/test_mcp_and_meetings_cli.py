import json
from datetime import datetime, timezone

from conftest import write_meta

from meetworker import history
from meetworker.annotations import Anchor, Annotations, save_annotations
from meetworker.cli import main
from meetworker.mcp_server import build_server


def make_library(cfg):
    d1 = write_meta(
        cfg.internal_sessions,
        "2026-12-10T09-00-00_lark",
        started_at="2026-12-10T02:00:00Z",
        ended_at="2026-12-10T03:00:00Z",
        visibility="tim",
    )
    (d1 / "transcript.json").write_text(
        json.dumps({
            "title": "Sprint Planning",
            "segments": [
                {"start": 10.0, "end": 15.0, "text": "Bahas target sprint", "speaker": "Peserta 1"},
                {"start": 65.0, "end": 70.0, "text": "Siapkan staging sekarang", "speaker": "Saya"},
                {"start": 125.0, "end": 130.0, "text": "Info gaji rahasia", "speaker": "Saya"},
                {"start": 180.0, "end": 190.0, "text": "Finalisasi jadwal rilis", "speaker": "Peserta 1"},
            ],
        }),
        encoding="utf-8",
    )
    (d1 / "summary.json").write_text(
        json.dumps({
            "status": "ok",
            "title": "Sprint Planning",
            "summary": ["Target sprint disepakati"],
            "decisions": ["Rilis Jumat"],
            "chapters": [
                {"title": "Pembukaan & Target", "start": "00:00:00", "end": "00:01:00", "summary": "Penentuan target sprint."},
                {"title": "Staging & Rilis", "start": "00:01:00", "end": "00:03:20", "summary": "Jadwal staging dan rilis."},
            ],
            "action_items": [{"title": "Siapkan staging", "mentioned_owner": "Rina", "include": True}],
        }),
        encoding="utf-8",
    )
    save_annotations(
        d1,
        Annotations(
            speakers={"Peserta 1": "Rina"},
            off_record=[Anchor(125.0, 130.0, "Info gaji rahasia")],
        ),
    )

    d2 = write_meta(
        cfg.internal_sessions,
        "2026-12-12T09-00-00_manual",
        started_at="2026-12-12T02:00:00Z",
        ended_at="2026-12-12T02:30:00Z",
        visibility="privat",
    )
    (d2 / "transcript.json").write_text(
        json.dumps({
            "title": "Catatan Pribadi",
            "segments": [{"start": 5.0, "end": 9.0, "text": "Evaluasi kontrak privat", "speaker": "Saya"}],
        }),
        encoding="utf-8",
    )
    return d1, d2


def _call_tool(server, name: str, **kwargs):
    tool = server._tool_manager._tools[name]
    return tool.fn(**kwargs)


def test_mcp_get_transcript_get_chapters_and_ranked_search(cfg):
    make_library(cfg)
    server = build_server(cfg, include_private=False)

    # Chapters
    chaps = _call_tool(server, "get_chapters", meeting_id="2026-12-10T09-00-00_lark")
    assert [c["title"] for c in chaps["chapters"]] == ["Pembukaan & Target", "Staging & Rilis"]

    # Filtered transcript by chapter and speaker (off_record excluded)
    sliced_ch2 = _call_tool(server, "get_transcript", meeting_id="2026-12-10T09-00-00_lark", chapter=2)
    assert [l["at"] for l in sliced_ch2["lines"]] == ["00:01:05", "00:03:00"]
    assert all("gaji" not in l["text"] for l in sliced_ch2["lines"])

    sliced_speaker = _call_tool(
        server,
        "get_transcript",
        meeting_id="2026-12-10T09-00-00_lark",
        from_time="00:00:05",
        to_time="03:10",
        speaker="rina",
    )
    assert [l["text"] for l in sliced_speaker["lines"]] == ["Bahas target sprint", "Finalisasi jadwal rilis"]

    bad = _call_tool(server, "get_transcript", meeting_id="2026-12-10T09-00-00_lark", chapter=9)
    assert "error" in bad

    # Search uses search.sqlite and hides private meetings
    hits = _call_tool(server, "search_meetings", query="stagging", days=365, limit=10)
    assert any(h["meeting_id"] == "2026-12-10T09-00-00_lark" for h in hits)
    assert _call_tool(server, "search_meetings", query="kontrak", days=365, limit=10) == []


def test_cli_meetings_list_show_search_and_chapters(cfg, capsys):
    make_library(cfg)

    # list --json (excludes private by default)
    assert main(["meetings", "list", "--json"], cfg=cfg) == 0
    rows = json.loads(capsys.readouterr().out)
    assert [r["id"] for r in rows] == ["2026-12-10T09-00-00_lark"]

    # list --include-private --json
    assert main(["meetings", "list", "--include-private", "--json"], cfg=cfg) == 0
    rows_priv = json.loads(capsys.readouterr().out)
    assert [r["id"] for r in rows_priv] == ["2026-12-12T09-00-00_manual", "2026-12-10T09-00-00_lark"]

    # chapters latest --json
    assert main(["meetings", "chapters", "latest", "--json"], cfg=cfg) == 0
    chaps = json.loads(capsys.readouterr().out)
    assert len(chaps) == 2 and chaps[0]["index"] == 1

    # show latest --chapter 2 --speaker saya --no-notes --json
    assert main(["meetings", "show", "latest", "--chapter", "2", "--speaker", "Saya", "--no-notes", "--json"], cfg=cfg) == 0
    shown = json.loads(capsys.readouterr().out)
    assert "summary" not in shown
    assert [l["text"] for l in shown["lines"]] == ["Siapkan staging sekarang"]

    # show latest --md --from 00:01:00 --to 00:03:00
    assert main(["meetings", "show", "latest", "--md", "--from", "00:01:00", "--to", "00:03:00"], cfg=cfg) == 0
    md = capsys.readouterr().out
    assert "## Bab" in md and "Siapkan staging sekarang" in md and "gaji rahasia" not in md

    # search --json
    assert main(["meetings", "search", "staging", "--json"], cfg=cfg) == 0
    search_hits = json.loads(capsys.readouterr().out)
    assert any(h["meeting_id"] == "2026-12-10T09-00-00_lark" for h in search_hits)

    # missing meeting exits 1
    assert main(["meetings", "show", "tidak-ada"], cfg=cfg) == 1
    assert "tidak ditemukan" in capsys.readouterr().err
