from pathlib import Path

import pytest

from meetworker.diarize import SherpaDiarizer, Token, Turn, assign_speakers, merge_minor_speakers, parse_whisper_tokens
from meetworker.segments import Segment


def tok(start, end, text):
    return Token(start, end, text)


def test_parse_whisper_tokens_skips_special_and_noise_segments():
    data = {"transcription": [
        {"text": " Oke kita mulai.", "offsets": {"from": 0, "to": 1500}, "tokens": [
            {"text": "[_BEG_]", "offsets": {"from": 0, "to": 0}},
            {"text": " Oke", "offsets": {"from": 0, "to": 400}},
            {"text": " kita", "offsets": {"from": 400, "to": 800}},
            {"text": " mulai.", "offsets": {"from": 800, "to": 1500}},
            {"text": "[_TT_75]", "offsets": {"from": 1500, "to": 1500}},
        ]},
        {"text": " [Musik]", "offsets": {"from": 1500, "to": 3000}, "tokens": [
            {"text": " [Musik]", "offsets": {"from": 1500, "to": 3000}},
        ]},
    ]}
    assert parse_whisper_tokens(data) == [tok(0.0, 0.4, " Oke"), tok(0.4, 0.8, " kita"), tok(0.8, 1.5, " mulai.")]


def test_assign_speakers_splits_by_turn_and_numbers_by_first_appearance():
    tokens = [tok(0.0, 0.5, " Halo"), tok(0.5, 1.0, " semua."), tok(2.0, 2.5, " Iya"), tok(2.5, 3.0, " mas."),
              tok(4.0, 4.5, " Lanjut.")]
    turns = [Turn(0.0, 1.2, 7), Turn(1.9, 3.1, 2), Turn(3.9, 5.0, 7)]
    assert assign_speakers(tokens, turns) == [
        Segment(0.0, 1.0, "Halo semua.", "Peserta 1"),
        Segment(2.0, 3.0, "Iya mas.", "Peserta 2"),
        Segment(4.0, 4.5, "Lanjut.", "Peserta 1"),
    ]


def test_assign_speakers_uses_nearest_turn_then_previous_speaker():
    tokens = [tok(0.0, 0.4, " A"), tok(1.5, 1.7, " B"), tok(10.0, 10.2, " C")]
    turns = [Turn(0.0, 1.0, 3)]
    # B is 0.6s after the turn -> nearest; C is far from any turn -> keeps previous speaker
    # (but starts a new segment after the long pause).
    assert assign_speakers(tokens, turns) == [Segment(0.0, 1.7, "A B", "Peserta 1"),
                                              Segment(10.0, 10.2, "C", "Peserta 1")]


def test_assign_speakers_without_turns_labels_everyone_peserta():
    assert assign_speakers([tok(0, 1, " Halo")], []) == [Segment(0, 1, "Halo", "Peserta")]


def test_same_speaker_is_split_at_pauses_so_segments_stay_local():
    """One speaker for a whole 1on1 must not become one 20-minute segment (breaks echo filtering)."""
    tokens = [tok(0.0, 0.5, " Satu"), tok(0.6, 1.0, " dua."), tok(5.0, 5.5, " Tiga.")]
    one_turn = [Turn(0.0, 6.0, 0)]
    assert assign_speakers(tokens, one_turn) == [Segment(0.0, 1.0, "Satu dua.", "Peserta 1"),
                                                 Segment(5.0, 5.5, "Tiga.", "Peserta 1")]
    assert len(assign_speakers(tokens, [])) == 2


def test_never_split_inside_a_word():
    """Subword tokens ("Ber" + "arti") stay together even across a long pause or a turn change."""
    tokens = [tok(0.0, 0.4, " Ber"), tok(3.0, 3.3, "arti"), tok(3.4, 3.8, " menunggu.")]
    assert assign_speakers(tokens, []) == [Segment(0.0, 3.8, "Berarti menunggu.", "Peserta")]
    turns = [Turn(0.0, 1.0, 0), Turn(2.5, 4.0, 1)]
    assert assign_speakers(tokens, turns) == [Segment(0.0, 3.3, "Berarti", "Peserta 1"),
                                              Segment(3.4, 3.8, "menunggu.", "Peserta 2")]


MODELS = Path("/Volumes/ExternalDisk/MeetRecorder/models")


@pytest.mark.skipif(not (MODELS / "sherpa-onnx-pyannote-segmentation-3-0/model.onnx").exists(),
                    reason="diarization models not installed")
def test_sherpa_diarizer_runs_on_silence(tmp_path):
    import numpy as np

    from meetworker.echo_gate import write_wav

    write_wav(tmp_path / "s.wav", np.zeros(16000 * 2, dtype=np.float32), 16000)
    d = SherpaDiarizer(MODELS / "sherpa-onnx-pyannote-segmentation-3-0/model.onnx",
                       MODELS / "3dspeaker_speech_eres2net_base_sv_zh-cn_3dspeaker_16k.onnx", threshold=1.1)
    assert d.turns(tmp_path / "s.wav") == []


def test_minor_voice_fragments_are_merged_into_the_nearest_real_speaker():
    turns = [Turn(0, 100, 0), Turn(100, 160, 1), Turn(50, 54, 7), Turn(158, 162, 8), Turn(300, 340, 2)]
    merged = merge_minor_speakers(sorted(turns, key=lambda t: t.start))
    assert [(t.start, t.speaker) for t in merged] == [(0, 0), (50, 0), (100, 1), (158, 1), (300, 2)]
    short = [Turn(0, 3, 0), Turn(3, 5, 1)]
    assert merge_minor_speakers(short) == short          # nobody is "major": leave a short call alone
    assert merge_minor_speakers([]) == []
