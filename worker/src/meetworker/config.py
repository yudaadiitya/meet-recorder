import os
import shutil
from dataclasses import dataclass
from pathlib import Path

from meetworker.models import whisper_for
from meetworker.settings import (DEFAULT_OPENAI_BASE_URL, DEFAULT_OPENAI_MODEL, find_tool, load_settings, volume_of)


def default_prompt_for(language: str) -> str:
    """Whisper imitates the prompt's style and language; keep empty for auto-detect so it is not biased."""
    if language == "id":
        return "Halo semua, kita mulai rapat kerja hari ini."
    if language == "en":
        return "Hello everyone, let's get started with today's meeting."
    return ""


@dataclass(frozen=True)
class Config:
    ssd_sessions: Path | None
    internal_sessions: Path
    ssd_volume: Path | None
    state_dir: Path
    ffmpeg: str
    whisper_bin: str
    whisper_model: Path
    vad_model: Path | None
    segmentation_model: Path | None = None
    embedding_model: Path | None = None
    # sherpa-onnx clustering distance; higher = fewer speakers. 1.1 tuned on a real 3-person Meet.
    diarization_threshold: float = 1.1
    vocabulary_file: Path | None = None
    gws_bin: str = "/opt/homebrew/bin/gws"
    claude_bin: str = "/opt/homebrew/bin/claude"
    codex_bin: str = "/opt/homebrew/bin/codex"
    summary_engine: str = "claude"    # claude | codex | api | openai_compat (settings.json)
    api_model: str = "claude-sonnet-5-5"
    openai_base_url: str = DEFAULT_OPENAI_BASE_URL
    openai_model: str = DEFAULT_OPENAI_MODEL
    redact: bool = True               # settings.json; secret words in <state>/secret-words.txt
    summary_language: str = "id"
    lark_bin: str = "/opt/homebrew/bin/lark-cli"
    language: str = "id"
    # Whisper imitates the prompt's style, so keep it a normal, punctuated sentence.
    prompt: str = "Halo semua, kita mulai rapat kerja hari ini."
    retention_days: int = 30
    max_attempts: int = 3
    user_name: str | None = None      # from settings.json; None = fall back to lark.json
    auto_save_lark: bool = False      # settings.json, full edition only: private Lark doc right after the summary
    auto_save_since: str | None = None
    voice_suggest: bool = False      # settings.json (None there = on in the full edition): voice fingerprints
    edition: str = "full"             # "personal" = the shared build: no Hermes, no routine docs (MEETREC_EDITION)

    @property
    def summary(self) -> "Engine":
        from meetworker.secrets import read_api_key, read_openai_api_key
        from meetworker.summarize import ENGINES, Engine
        return Engine(kind=self.summary_engine if self.summary_engine in ENGINES else "claude",
                      claude_bin=self.claude_bin, codex_bin=self.codex_bin, api_model=self.api_model,
                      api_key=read_api_key, openai_base_url=self.openai_base_url,
                      openai_model=self.openai_model, openai_api_key=read_openai_api_key)

    @property
    def session_roots(self) -> tuple[Path, ...]:
        return tuple(root for root in (self.ssd_sessions, self.internal_sessions) if root is not None)


def ensure_vocabulary(state_dir: Path) -> Path:
    """Each user has their own vocabulary.txt in the state dir; first run copies the bundled starter list."""
    target = state_dir / "vocabulary.txt"
    if not target.exists():
        state_dir.mkdir(parents=True, exist_ok=True)
        bundled = Path(__file__).resolve().parents[2] / "vocabulary.txt"
        if bundled.exists():
            shutil.copyfile(bundled, target)
        else:
            target.write_text("# Satu istilah per baris (nama produk, fitur, anggota tim).\n", encoding="utf-8")
    return target


def default_config(state_dir: Path | None = None, tool_dirs: list[Path] | None = None) -> Config:
    state = state_dir or Path.home() / "Library/Application Support/MeetRecorder"
    settings = load_settings(state)
    models = settings.models_dir or state / "models"
    external = settings.external_sessions_dir

    def tool(name: str) -> str:
        return find_tool(name, tool_dirs) or f"/opt/homebrew/bin/{name}"

    edition = os.environ.get("MEETREC_EDITION", "full")
    stt_lang = settings.stt_language or ("id" if edition == "full" else "auto")
    return Config(
        ssd_sessions=external,
        internal_sessions=state / "sessions",
        ssd_volume=volume_of(external) if external else None,
        state_dir=state,
        ffmpeg=tool("ffmpeg"),
        whisper_bin=tool("whisper-cli"),
        whisper_model=models / whisper_for(edition, models).path,
        vad_model=models / "ggml-silero-v5.1.2.bin",
        segmentation_model=models / "sherpa-onnx-pyannote-segmentation-3-0/model.onnx",
        embedding_model=models / "3dspeaker_speech_eres2net_base_sv_zh-cn_3dspeaker_16k.onnx",
        vocabulary_file=ensure_vocabulary(state),
        gws_bin=tool("gws"),
        claude_bin=tool("claude"),
        codex_bin=tool("codex"),
        summary_engine=settings.summary_engine,
        api_model=settings.api_model,
        openai_base_url=settings.openai_base_url,
        openai_model=settings.openai_model,
        redact=settings.redact,
        summary_language=settings.summary_language,
        lark_bin=tool("lark-cli"),
        language=stt_lang,
        prompt=default_prompt_for(stt_lang),
        retention_days=settings.retention_days,
        user_name=settings.user_name,
        auto_save_lark=settings.auto_save_lark and edition == "full",
        auto_save_since=settings.auto_save_since,
        voice_suggest=settings.voice_suggest if settings.voice_suggest is not None else edition == "full",
        edition=edition,
    )
