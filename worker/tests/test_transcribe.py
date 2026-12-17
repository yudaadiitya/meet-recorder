import json
from pathlib import Path

from meetworker.audio import archive_cmd, whisper_wav_cmd
from meetworker.segments import Segment
from meetworker.transcribe import (apply_corrections, build_prompt, build_whisper_cmd, load_corrections,
                                  load_vocabulary, parse_whisper_json)

FIXTURES = Path(__file__).parent / "fixtures"


def test_whisper_cmd_locks_language_and_enables_vad_and_prompt(cfg, tmp_path):
    cmd = build_whisper_cmd(cfg, tmp_path / "mic.wav", tmp_path / "mic", "Peserta: Budi, Sari")
    assert cmd[:5] == ["whisper-cli", "-m", str(cfg.whisper_model), "-f", str(tmp_path / "mic.wav")]
    assert cmd[cmd.index("-l") + 1] == "id"
    assert cmd[cmd.index("-of") + 1] == str(tmp_path / "mic")
    assert "-oj" in cmd
    assert cmd[cmd.index("--vad-model") + 1] == str(cfg.vad_model)
    assert cmd[-3:] == ["--carry-initial-prompt", "--prompt", "Peserta: Budi, Sari"]


def test_parse_whisper_json_converts_offsets_and_drops_annotations():
    data = json.loads((FIXTURES / "whisper_system.json").read_text())
    assert parse_whisper_json(data, "Peserta") == [
        Segment(1.0, 4.2, "Oke, kita mulai sprint review hari ini.", "Peserta"),
        Segment(5.0, 9.5, "Budi tolong deploy ke staging hari Jumat ya.", "Peserta"),
    ]


def test_full_json_flag_for_token_timestamps(cfg, tmp_path):
    cmd = build_whisper_cmd(cfg, tmp_path / "s.wav", tmp_path / "s", "", full=True)
    assert "-ojf" in cmd and "-oj" not in cmd and "--prompt" not in cmd
    assert "--vad" not in cmd  # token times must stay on the real timeline


def test_vocabulary_file_and_prompt(tmp_path):
    vocab = tmp_path / "vocabulary.txt"
    vocab.write_text("# produk\nwireframe\n\nAI interview\n  Orbit  \n", encoding="utf-8")
    terms = load_vocabulary(vocab)
    assert terms == ["wireframe", "AI interview", "Orbit"]
    assert build_prompt("Rapat kerja.", terms) == "Rapat kerja. Hari ini kita bahas wireframe, AI interview, Orbit."
    assert build_prompt("Rapat kerja.", []) == "Rapat kerja."
    assert load_vocabulary(tmp_path / "missing.txt") == []
    long = build_prompt("Rapat.", [f"istilah{i}" for i in range(500)], max_chars=120)
    assert len(long) <= 120 and long.endswith(".")


def test_parse_drops_known_silence_hallucinations():
    data = {"transcription": [
        {"offsets": {"from": 0, "to": 2000}, "text": " Terima kasih telah menonton!"},
        {"offsets": {"from": 2000, "to": 4000}, "text": " Jangan lupa like dan subscribe ya."},
        {"offsets": {"from": 4000, "to": 6000}, "text": " Terima kasih, nanti saya kabari."},
    ]}
    assert [s.text for s in parse_whisper_json(data, "Saya")] == ["Terima kasih, nanti saya kabari."]


def test_ffmpeg_commands():
    assert whisper_wav_cmd("ffmpeg", Path("a.caf"), Path("a.wav"))[-7:] == [
        "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", "a.wav"]
    assert archive_cmd("ffmpeg", Path("a.caf"), Path("a.m4a"))[-7:] == [
        "-ac", "1", "-c:a", "aac", "-b:a", "48k", "a.m4a"]


def test_corrections_from_vocabulary(tmp_path):
    vocab = tmp_path / "vocabulary.txt"
    vocab.write_text("BetaApp <= Orbit, Orbi  # alat test\nRaka <= Viri\nwireframe\n", encoding="utf-8")
    assert load_vocabulary(vocab) == ["BetaApp", "Raka", "wireframe"]
    rules = load_corrections(vocab)
    assert apply_corrections("yang di Orbi juga, orbit-nya, Viri ada update? Orbital", rules) == \
        "yang di BetaApp juga, BetaApp-nya, Raka ada update? Orbital"
    assert apply_corrections("tanpa aturan", []) == "tanpa aturan"


def test_corrections_keep_nya_suffix_and_leave_verbs_and_longer_words(tmp_path):
    vocab = tmp_path / "vocabulary.txt"
    vocab.write_text("PulseApp <= pulseappr, pulseapp\n", encoding="utf-8")
    rules = load_corrections(vocab)
    text = "new pulseapprnya, pulseappnya ini, pulseappr as a service, coba pulseapprin dulu, export pulseappring"
    assert apply_corrections(text, rules) == \
        "new PulseAppnya, PulseAppnya ini, PulseApp as a service, coba pulseapprin dulu, export pulseappring"


def test_multiword_alias_tolerates_punctuation_between_words(tmp_path):
    vocab = tmp_path / "vocabulary.txt"
    vocab.write_text("AI interview <= air interview\n", encoding="utf-8")
    assert apply_corrections("Report, air, interview. Lalu air interview-nya", load_corrections(vocab)) == \
        "Report, AI interview. Lalu AI interview-nya"


def test_looping_words_are_cut_but_real_repetition_is_kept():
    from meetworker.transcribe import collapse_repeats

    assert collapse_repeats("hai " * 22 + "ini") == "hai hai hai ini"
    assert collapse_repeats("Enggak, enggak, enggak, enggak. Oke") == "Enggak, enggak, enggak, enggak. Oke"
    assert collapse_repeats("Iya iya iya iya iya. Siap.") == "Iya iya iya iya iya. Siap."
    assert collapse_repeats("RING, RING, RING, RING. Iya") == "RING, RING, RING, RING. Iya"
    assert collapse_repeats("ya " * 6 + "betul") == "ya ya ya betul" and collapse_repeats("") == ""
