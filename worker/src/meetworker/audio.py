from pathlib import Path


def _ffmpeg(ffmpeg: str, src: Path) -> list[str]:
    return [ffmpeg, "-nostdin", "-y", "-loglevel", "error", "-i", str(src)]


def whisper_wav_cmd(ffmpeg: str, src: Path, dst: Path) -> list[str]:
    """16 kHz mono 16-bit WAV, the input whisper.cpp expects."""
    return _ffmpeg(ffmpeg, src) + ["-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", str(dst)]


def archive_cmd(ffmpeg: str, src: Path, dst: Path) -> list[str]:
    """Compact mono AAC kept for 30 days (~22 MB per hour per track)."""
    return _ffmpeg(ffmpeg, src) + ["-ac", "1", "-c:a", "aac", "-b:a", "48k", str(dst)]
