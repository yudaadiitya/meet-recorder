import numpy as np

from meetworker.echo_gate import (dilate, envelope_db, gate_mic, keep_mask, map_span, map_time, own_voice_mask,
                                  read_wav,
                                  speech_regions, write_wav)

SR = 16000


def tone(seconds: float, amp: float, freq: float = 220.0) -> np.ndarray:
    t = np.arange(int(SR * seconds)) / SR
    return (amp * np.sin(2 * np.pi * freq * t)).astype(np.float32)


def silence(seconds: float) -> np.ndarray:
    return np.zeros(int(SR * seconds), dtype=np.float32)


def scenario():
    """0-2s participant speaks (echo leaks into mic), 2-3s quiet, 3-4s I speak, 4-5s we overlap."""
    noise = np.random.default_rng(0).normal(0, 0.001, int(SR * 5)).astype(np.float32)
    system = np.concatenate([tone(2, 0.3), silence(1), silence(1), tone(1, 0.3)])
    mine = np.concatenate([silence(3), tone(1, 0.2, 330), tone(1, 0.4, 330)])
    mic = 0.13 * system + mine + noise  # ~-17.7 dB echo, like the real recording
    return mic, system


def test_envelope_db_frames_and_level():
    db = envelope_db(tone(1, 0.5), SR)
    assert len(db) == 10
    assert abs(db[3] - 20 * np.log10(0.5 / np.sqrt(2))) < 0.5


def test_own_voice_mask_rejects_echo_keeps_own_and_overlap():
    mic, system = scenario()
    mask = own_voice_mask(envelope_db(mic, SR), envelope_db(system, SR))
    assert not mask[:20].any()          # echo only
    assert not mask[20:30].any()        # silence
    assert mask[31:39].all()            # my speech
    assert mask[41:49].all()            # I talk over the participant, louder than the echo


def test_own_voice_mask_without_any_participant_audio():
    mic = np.concatenate([silence(1), tone(1, 0.2)]) + 0.001
    system = silence(2)
    mask = own_voice_mask(envelope_db(mic, SR), envelope_db(system, SR))
    assert not mask[:10].any() and mask[11:19].all()


def test_dilate_pads_both_sides():
    m = np.array([0, 0, 0, 1, 0, 0, 0], dtype=bool)
    assert dilate(m, 2).tolist() == [False, True, True, True, True, True, False]


def test_speech_regions_merge_short_gaps():
    active = np.array([1, 1, 0, 1, 1, 0, 0, 0, 0, 1], dtype=bool)
    assert speech_regions(active, max_gap=2) == [(0, 5), (9, 10)]


def test_keep_mask_keeps_whole_own_utterances_and_drops_echo():
    mic, system = scenario()
    keep = keep_mask(envelope_db(mic, SR), envelope_db(system, SR), pad=0)
    assert not keep[:20].any()           # echo-only stretch
    assert keep[30:50].all()             # my speech + me talking over the participant


def test_soft_own_voice_while_participants_silent_is_kept():
    """A quiet USB mic: my voice only ~6 dB above the noise floor (below the 8 dB echo margin)."""
    rng = np.random.default_rng(1)
    mic = rng.normal(0, 0.001, SR * 3).astype(np.float32)
    mic[SR: 2 * SR] += tone(1, 0.0028, 330)
    system = silence(3)
    keep = keep_mask(envelope_db(mic, SR), envelope_db(system, SR), pad=0)
    assert keep[11:19].all() and not keep[:8].any() and not keep[22:].any()


def test_gate_mic_writes_only_my_utterances_with_a_time_map(tmp_path):
    mic, system = scenario()
    write_wav(tmp_path / "mic.wav", mic, SR)
    write_wav(tmp_path / "system.wav", system, SR)
    mapping = gate_mic(tmp_path / "mic.wav", tmp_path / "system.wav", tmp_path / "gated.wav")
    out, sr = read_wav(tmp_path / "gated.wav")
    assert sr == SR
    assert len(mapping) == 1
    comp_start, orig_start, duration = mapping[0]
    assert comp_start == 0.0 and 2.7 <= orig_start <= 3.0 and 1.9 <= duration <= 2.4
    assert abs(len(out) / SR - duration) < 0.05        # echo-only seconds are not in the output at all
    assert np.abs(out[int(SR * 0.4): int(SR * 0.9)]).max() > 0.1


def test_gate_mic_without_own_speech_returns_empty_map(tmp_path):
    system = tone(2, 0.3)
    write_wav(tmp_path / "mic.wav", 0.13 * system + 0.001, SR)
    write_wav(tmp_path / "system.wav", system, SR)
    assert gate_mic(tmp_path / "mic.wav", tmp_path / "system.wav", tmp_path / "gated.wav") == []


def test_map_time_back_to_original_timeline():
    mapping = [(0.0, 64.0, 3.0), (4.5, 112.0, 2.0)]   # 1.5 s gap between pieces in the compressed audio
    assert map_time(1.0, mapping) == 65.0
    assert map_time(5.0, mapping) == 112.5
    assert map_time(3.4, mapping) == 67.0               # inside the gap -> snaps to nearest piece edge
    assert map_time(9.0, mapping) == 114.0


def test_map_span_keeps_a_token_inside_the_piece_it_starts_in():
    mapping = [(0.0, 64.0, 3.0), (4.5, 112.0, 2.0)]
    assert map_span(2.8, 3.6, mapping) == (66.8, 67.0)     # end falls in the gap: clamp to this piece, not the next
    assert map_span(4.6, 4.9, mapping) == (112.1, 112.4)
    assert map_span(3.9, 4.2, mapping) == (112.0, 112.0)   # starts in the gap nearer the next piece
