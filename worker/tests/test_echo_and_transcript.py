from datetime import datetime, timezone

from meetworker.echo_filter import containment, drop_echo
from meetworker.segments import Segment
from meetworker.calendar_context import MeetingContext
from meetworker.session import SessionMeta
from meetworker.transcript import coalesce, fmt_ts, load_segments, merge, render_markdown, to_json

SYSTEM = [Segment(5.0, 9.5, "Budi tolong deploy ke staging hari Jumat ya.", "Peserta")]


def test_containment_is_case_and_punctuation_insensitive():
    assert containment("Deploy ke STAGING!", "budi tolong deploy ke staging") == 1.0
    assert containment("", "apa saja") == 0.0


def test_mic_segment_repeating_participant_speech_is_echo():
    echo = Segment(5.3, 9.6, "tolong deploy ke staging hari Jumat", "Saya")
    assert drop_echo([echo], SYSTEM) == []


def test_own_speech_at_same_time_is_kept():
    mine = Segment(6.0, 8.0, "siap, nanti saya cek dulu servernya", "Saya")
    assert drop_echo([mine], SYSTEM) == [mine]


def test_same_words_far_apart_in_time_are_kept():
    later = Segment(60.0, 63.0, "deploy ke staging hari Jumat", "Saya")
    assert drop_echo([later], SYSTEM) == [later]


def test_long_participant_segment_only_counts_words_near_in_time():
    words = [f"kata{i}" for i in range(60)]
    words[2:6] = ["jadinya", "mau", "yang", "ini"]          # said at ~2-6 s
    words[30:34] = ["tolong", "deploy", "ke", "staging"]     # said at ~30-34 s
    long = [Segment(0.0, 60.0, " ".join(words), "Peserta 3")]
    mine = Segment(30.0, 33.0, "jadinya mau yang ini", "Saya")
    echo = Segment(30.0, 33.0, "tolong deploy ke staging", "Saya")
    assert drop_echo([mine, echo], long) == [mine]


def test_merge_orders_by_time_and_coalesce_joins_same_speaker():
    a = Segment(0.0, 2.0, "Halo semua.", "Saya")
    b = Segment(2.5, 4.0, "Kita mulai.", "Saya")
    c = Segment(3.0, 6.0, "Oke.", "Peserta")
    merged = merge([a, b], [c])
    assert merged == [a, b, c]
    assert coalesce([a, b]) == [Segment(0.0, 4.0, "Halo semua. Kita mulai.", "Saya")]
    assert coalesce([a, c, b]) == [a, c, b]


def test_fmt_ts():
    assert fmt_ts(0) == "00:00:00"
    assert fmt_ts(3725.9) == "01:02:05"


def test_render_markdown_and_json():
    meta = SessionMeta("2026-10-01T09-30-00_lark", "lark", "privat", "recorded",
                       datetime(2026, 10, 1, 2, 30, tzinfo=timezone.utc), None)
    segs = [Segment(65.0, 67.0, "Oke kita mulai.", "Peserta")]
    md = render_markdown(meta, segs)
    assert md.startswith("# Transkrip 2026-10-01T09-30-00_lark")
    assert "- Visibilitas: privat" in md
    assert "**[00:01:05] Peserta:** Oke kita mulai." in md
    data = to_json(meta, segs)
    assert data["schema"] == "meetrec.transcript.v1"
    assert data["segments"] == [{"id": 0, "start": 65.0, "end": 67.0, "text": "Oke kita mulai.", "speaker": "Peserta"}]


def test_render_with_calendar_context():
    meta = SessionMeta("s", "arc", "tim", "recorded", datetime(2026, 10, 1, 1, 57, tzinfo=timezone.utc), None)
    ctx = MeetingContext("Weekly - Apollo Team", ("Raka Putra", "budi"), ("Raka Putra",), "google")
    md = render_markdown(meta, [], ctx)
    assert md.startswith("# Weekly - Apollo Team")
    assert "- Peserta (undangan): Raka Putra, budi" in md
    data = to_json(meta, [], ctx)
    assert data["title"] == "Weekly - Apollo Team" and data["attendees"] == ["Raka Putra", "budi"]
    assert data["calendar_source"] == "google"
    assert to_json(meta, [])["title"] is None


def test_load_segments_roundtrip(tmp_path):
    meta = SessionMeta("s", "arc", "tim", "recorded", datetime(2026, 10, 1, 1, 57, tzinfo=timezone.utc), None)
    segs = [Segment(1.0, 2.0, "Halo.", "Saya"), Segment(2.5, 3.0, "Hai.", "Peserta 1")]
    import json
    (tmp_path / "transcript.json").write_text(json.dumps(to_json(meta, segs)))
    assert load_segments(tmp_path / "transcript.json") == segs
