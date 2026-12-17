"""Speech and speaker models: where they come from, whether they are installed, and a resumable, verified download.

Sizes and SHA-256 sums are those of the files this app was tuned with (the Hugging Face ETags match them).
"""

import bz2
import hashlib
import tarfile
import urllib.error
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Callable

Progress = Callable[[int, int], None]
CHUNK = 1 << 20


class ModelError(RuntimeError):
    pass


@dataclass(frozen=True)
class Model:
    id: str
    group: str              # whisper | vad | diarization
    name: str
    url: str
    path: str               # relative to the models folder
    size: int               # bytes of the installed file
    sha256: str
    archive_member: str | None = None   # the file to take out of a .tar.bz2 download


WHISPER_FULL = Model("whisper", "whisper", "Whisper large-v3-turbo (transkripsi)",
                     "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin",
                     "ggml-large-v3-turbo.bin", 1624555275,
                     "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69")
# The shared (personal) build: the same model quantized to 5 bits, about a third of the download, nearly the same text.
WHISPER_COMPACT = Model("whisper", "whisper", "Whisper large-v3-turbo q5_0 (transkripsi)",
                        "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin",
                        "ggml-large-v3-turbo-q5_0.bin", 574041195,
                        "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2")


def _present(model: Model, models_dir: Path | None) -> bool:
    target = models_dir / model.path if models_dir else None
    return bool(target and target.is_file() and target.stat().st_size == model.size)


def whisper_for(edition: str, models_dir: Path | None = None) -> Model:
    """The shared build wants the compact model, but keeps using the full one if that is what is already downloaded
    (installed from an older kit), instead of asking for another download."""
    if edition != "personal":
        return WHISPER_FULL
    if not _present(WHISPER_COMPACT, models_dir) and _present(WHISPER_FULL, models_dir):
        return WHISPER_FULL
    return WHISPER_COMPACT


MODELS = [
    WHISPER_FULL,
    Model("vad", "vad", "Silero VAD (deteksi suara)",
          "https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v5.1.2.bin",
          "ggml-silero-v5.1.2.bin", 885098, "29940d98d42b91fbd05ce489f3ecf7c72f0a42f027e4875919a28fb4c04ea2cf"),
    Model("segmentation", "diarization", "pyannote segmentation (pemisah pembicara)",
          "https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-segmentation-models/"
          "sherpa-onnx-pyannote-segmentation-3-0.tar.bz2",
          "sherpa-onnx-pyannote-segmentation-3-0/model.onnx", 5992913,
          "220ad67ca923bef2fa91f2390c786097bf305bceb5e261d4af67b38e938e1079",
          archive_member="sherpa-onnx-pyannote-segmentation-3-0/model.onnx"),
    Model("embedding", "diarization", "3D-Speaker embedding (pembeda suara)",
          "https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/"
          "3dspeaker_speech_eres2net_base_sv_zh-cn_3dspeaker_16k.onnx",
          "3dspeaker_speech_eres2net_base_sv_zh-cn_3dspeaker_16k.onnx", 39593761,
          "1a331345f04805badbb495c775a6ddffcdd1a732567d5ec8b3d5749e3c7a5e4b"),
]


def catalog(edition: str, models_dir: Path | None = None) -> list[Model]:
    """The models this edition downloads: its whisper model plus the shared VAD and speaker models."""
    return [whisper_for(edition, models_dir), *MODELS[1:]]


def models_status(models: list[Model], models_dir: Path) -> dict[str, bool]:
    """Installed = the file exists with the expected size (the checksum was verified when it was downloaded)."""
    status = {}
    for model in models:
        target = models_dir / model.path
        status[model.id] = target.is_file() and target.stat().st_size == model.size
    return status


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while chunk := handle.read(CHUNK):
            digest.update(chunk)
    return digest.hexdigest()


def _fetch(url: str, part: Path, progress: Progress) -> None:
    """Download `url` into `part`, continuing from what is already there."""
    have = part.stat().st_size if part.exists() else 0
    request = urllib.request.Request(url, headers={"Range": f"bytes={have}-"} if have else {})
    try:
        response = urllib.request.urlopen(request, timeout=60)  # noqa: S310 (fixed https URLs from MODELS)
    except urllib.error.HTTPError as exc:
        if exc.code == 416:                                       # the .part is already complete
            progress(have, have)
            return
        raise ModelError(f"unduhan gagal: HTTP {exc.code} dari {url}") from exc
    except (urllib.error.URLError, OSError) as exc:
        raise ModelError(f"unduhan gagal: {exc}") from exc
    with response:
        resumed = response.status == 206
        total = (have if resumed else 0) + int(response.headers.get("Content-Length") or 0)
        done = have if resumed else 0
        with part.open("ab" if resumed else "wb") as out:
            while chunk := response.read(CHUNK):
                out.write(chunk)
                done += len(chunk)
                progress(done, total)


def download_model(model: Model, models_dir: Path, progress: Progress) -> Path:
    target = models_dir / model.path
    if target.is_file() and target.stat().st_size == model.size:
        return target
    target.parent.mkdir(parents=True, exist_ok=True)
    part = (target.parent / Path(model.url).name if model.archive_member else target).with_name(
        (Path(model.url).name if model.archive_member else target.name) + ".part")
    try:
        _fetch(model.url, part, progress)
        if model.archive_member:
            with tarfile.open(fileobj=bz2.BZ2File(part), mode="r|") as archive:
                for member in archive:
                    if member.name == model.archive_member:
                        target.write_bytes(archive.extractfile(member).read())
                        break
                else:
                    raise ModelError(f"{model.archive_member} tidak ada di arsip")
            part.unlink()
        else:
            part.rename(target)
        if _sha256(target) != model.sha256:
            raise ModelError(f"checksum tidak cocok untuk {model.name}")
    except ModelError as exc:
        if "checksum" in str(exc):
            target.unlink(missing_ok=True)
            part.unlink(missing_ok=True)
        raise
    return target
