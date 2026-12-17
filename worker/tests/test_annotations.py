import json

from meetworker.annotations import (Anchor, Annotations, Edit, apply, load_annotations, reanchor, remap_speakers,
                                    save_annotations)
from meetworker.segments import Segment

SEGS = [
    Segment(0.0, 4.0, "Oke kita mulai.", "Peserta 1"),
    Segment(5.0, 9.0, "Oh, Orbit dulu. Oh iya, udah.", "Peserta 2"),
    Segment(10.0, 12.0, "Siap.", "Saya"),
]


def test_missing_file_is_empty_and_roundtrip_is_atomic(tmp_path):
    assert load_annotations(tmp_path) == Annotations()
    ann = Annotations(speakers={"Peserta 2": "Raka"},
                      edits=[Edit(1, Anchor(5.0, 9.0, "Oh, Orbit dulu. Oh iya, udah."), "Oh, BetaApp dulu. Oh iya, udah.")])
    save_annotations(tmp_path, ann)
    raw = json.loads((tmp_path / "annotations.json").read_text())
    assert raw["schema"] == 1 and raw["speakers"] == {"Peserta 2": "Raka"}
    assert raw["edits"][0] == {"segment_id": 1, "anchor": {"start": 5.0, "end": 9.0, "text": "Oh, Orbit dulu. Oh iya, udah."},
                               "text": "Oh, BetaApp dulu. Oh iya, udah.", "speaker": None, "orphaned": False}
    assert load_annotations(tmp_path) == ann
    assert not list(tmp_path.glob("*.tmp"))


def test_apply_edits_then_names():
    ann = Annotations(speakers={"Peserta 2": "Raka", "Peserta 1": "Nadia"},
                      edits=[Edit(1, Anchor(5.0, 9.0, "x"), "Oh, BetaApp dulu."),
                             Edit(0, Anchor(0.0, 4.0, "y"), "Oke kita mulai.", speaker="Peserta 2")])
    assert apply(SEGS, ann) == [
        Segment(0.0, 4.0, "Oke kita mulai.", "Raka"),     # per-line speaker override, then renamed
        Segment(5.0, 9.0, "Oh, BetaApp dulu.", "Raka"),
        Segment(10.0, 12.0, "Siap.", "Saya"),
    ]


def test_apply_ignores_orphaned_edits():
    ann = Annotations(edits=[Edit(0, Anchor(0, 4, "x"), "HILANG", orphaned=True)])
    assert apply(SEGS, ann)[0].text == "Oke kita mulai."


def test_reanchor_follows_shifted_and_reworded_segment():
    edit = Edit(1, Anchor(5.0, 9.0, "Oh, Orbit dulu. Oh iya, udah."), "Oh, BetaApp dulu. Oh iya, udah.")
    new = [Segment(0.0, 4.2, "Oke, kita mulai.", "Peserta 1"),
           Segment(4.3, 4.9, "Hmm.", "Peserta 3"),
           Segment(5.2, 9.1, "Oh, BetaApp dulu. Oh iya udah.", "Peserta 2")]
    [moved] = reanchor(Annotations(edits=[edit]), new).edits
    assert moved.segment_id == 2 and not moved.orphaned
    assert moved.anchor == Anchor(5.2, 9.1, "Oh, BetaApp dulu. Oh iya udah.")
    assert moved.text == "Oh, BetaApp dulu. Oh iya, udah."


def test_reanchor_marks_unmatched_edit_orphaned_and_keeps_it():
    edit = Edit(1, Anchor(5.0, 9.0, "Oh, Orbit dulu. Oh iya, udah."), "Oh, BetaApp dulu.")
    new = [Segment(5.0, 9.0, "Sesuatu yang sama sekali berbeda dibahas di sini.", "Peserta 2")]
    [kept] = reanchor(Annotations(edits=[edit]), new).edits
    assert kept.orphaned and kept.text == "Oh, BetaApp dulu." and kept.anchor == edit.anchor


def test_remap_speakers_follows_relabelled_diarization():
    old = [Segment(0, 10, "a", "Peserta 1"), Segment(10, 30, "b", "Peserta 2"), Segment(30, 32, "c", "Saya")]
    new = [Segment(0, 10, "a", "Peserta 2"), Segment(10, 30, "b", "Peserta 1"), Segment(30, 32, "c", "Saya")]
    assert remap_speakers(old, new, {"Peserta 2": "Raka", "Peserta 1": "Nadia"}) == {"Peserta 1": "Raka",
                                                                                     "Peserta 2": "Nadia"}
    assert remap_speakers(old, [Segment(0, 5, "z", "Peserta 9")], {"Peserta 2": "Raka"}) == {}
