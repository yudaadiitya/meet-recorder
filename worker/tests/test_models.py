import bz2
import hashlib
import io
import json
import tarfile
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer

import pytest

from meetworker.models import Model, ModelError, download_model, models_status


class Server:
    """Serves in-memory files with Range support, like Hugging Face / GitHub releases."""

    def __init__(self, files: dict[str, bytes]):
        files_ref = files
        self.hits: list[str | None] = []
        hits = self.hits

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                body = files_ref.get(self.path)
                if body is None:
                    self.send_error(404)
                    return
                rng = self.headers.get("Range")
                hits.append(rng)
                start = int(rng.split("=")[1].rstrip("-")) if rng else 0
                self.send_response(206 if rng else 200)
                self.send_header("Content-Length", str(len(body) - start))
                self.end_headers()
                self.wfile.write(body[start:])

        self.httpd = HTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()
        self.base = f"http://127.0.0.1:{self.httpd.server_port}"

    def close(self):
        self.httpd.shutdown()


@pytest.fixture
def server():
    payload = bytes(range(256)) * 400                      # 102 400 bytes
    tar = io.BytesIO()
    with tarfile.open(fileobj=tar, mode="w") as archive:
        info = tarfile.TarInfo("pack-3-0/model.onnx")
        info.size = 5
        archive.addfile(info, io.BytesIO(b"onnx!"))
    srv = Server({"/big.bin": payload, "/pack.tar.bz2": bz2.compress(tar.getvalue())})
    yield srv, payload
    srv.close()


def model_for(srv, payload, **kw):
    return Model(id="whisper", group="whisper", name="Whisper", url=srv.base + "/big.bin", path="sub/big.bin",
                 size=len(payload), sha256=hashlib.sha256(payload).hexdigest(), **kw)


def test_download_verifies_checksum_and_reports_progress(tmp_path, server):
    srv, payload = server
    seen = []
    download_model(model_for(srv, payload), tmp_path, lambda done, total: seen.append((done, total)))
    assert (tmp_path / "sub/big.bin").read_bytes() == payload
    assert seen[-1] == (len(payload), len(payload)) and not list(tmp_path.rglob("*.part"))


def test_interrupted_download_resumes_from_the_part_file(tmp_path, server):
    srv, payload = server
    (tmp_path / "sub").mkdir()
    (tmp_path / "sub/big.bin.part").write_bytes(payload[:40_000])
    download_model(model_for(srv, payload), tmp_path, lambda *a: None)
    assert (tmp_path / "sub/big.bin").read_bytes() == payload
    assert srv.hits == ["bytes=40000-"]


def test_corrupt_download_is_rejected_and_removed(tmp_path, server):
    srv, payload = server
    bad = Model(id="x", group="whisper", name="X", url=srv.base + "/big.bin", path="big.bin", size=len(payload),
                sha256="0" * 64)
    with pytest.raises(ModelError, match="checksum"):
        download_model(bad, tmp_path, lambda *a: None)
    assert not (tmp_path / "big.bin").exists() and not (tmp_path / "big.bin.part").exists()
    with pytest.raises(ModelError, match="404"):
        download_model(Model(id="y", group="whisper", name="Y", url=srv.base + "/nope", path="y.bin", size=1,
                             sha256="0" * 64), tmp_path, lambda *a: None)


def test_valid_existing_file_is_not_downloaded_again(tmp_path, server):
    srv, payload = server
    model = model_for(srv, payload)
    download_model(model, tmp_path, lambda *a: None)
    srv.hits.clear()
    download_model(model, tmp_path, lambda *a: None)
    assert srv.hits == []


def test_archive_member_is_extracted(tmp_path, server):
    srv, _ = server
    model = Model(id="seg", group="diarization", name="Seg", url=srv.base + "/pack.tar.bz2",
                  path="pack-3-0/model.onnx", size=5, sha256=hashlib.sha256(b"onnx!").hexdigest(),
                  archive_member="pack-3-0/model.onnx")
    download_model(model, tmp_path, lambda *a: None)
    assert (tmp_path / "pack-3-0/model.onnx").read_bytes() == b"onnx!"


def test_status_tells_missing_from_present_by_size(tmp_path, server):
    srv, payload = server
    model = model_for(srv, payload)
    assert models_status([model], tmp_path) == {"whisper": False}
    (tmp_path / "sub").mkdir()
    (tmp_path / "sub/big.bin").write_bytes(payload[:10])
    assert models_status([model], tmp_path) == {"whisper": False}      # wrong size = incomplete
    (tmp_path / "sub/big.bin").write_bytes(payload)
    assert models_status([model], tmp_path) == {"whisper": True}
    json.dumps(models_status([model], tmp_path))


def test_shared_edition_downloads_the_compact_whisper_and_the_full_app_keeps_large():
    from meetworker.models import catalog

    personal = {m.id: m.path for m in catalog("personal")}
    full = {m.id: m.path for m in catalog("full")}
    assert personal["whisper"] == "ggml-large-v3-turbo-q5_0.bin"
    assert full["whisper"] == "ggml-large-v3-turbo.bin"
    assert {k: v for k, v in personal.items() if k != "whisper"} == {k: v for k, v in full.items() if k != "whisper"}


def test_config_points_at_the_edition_whisper_model(tmp_path, monkeypatch):
    from meetworker.config import default_config

    monkeypatch.setenv("MEETREC_EDITION", "personal")
    assert default_config(tmp_path, []).whisper_model.name == "ggml-large-v3-turbo-q5_0.bin"
    monkeypatch.setenv("MEETREC_EDITION", "full")
    assert default_config(tmp_path, []).whisper_model.name == "ggml-large-v3-turbo.bin"


def test_shared_edition_keeps_a_full_model_downloaded_by_an_older_kit(tmp_path):
    from meetworker.models import WHISPER_COMPACT, WHISPER_FULL, whisper_for

    assert whisper_for("personal", tmp_path) is WHISPER_COMPACT          # nothing downloaded yet
    with open(tmp_path / WHISPER_FULL.path, "wb") as f:
        f.truncate(WHISPER_FULL.size)
    assert whisper_for("personal", tmp_path) is WHISPER_FULL             # older kit: reuse it, no new download
    with open(tmp_path / WHISPER_COMPACT.path, "wb") as f:
        f.truncate(WHISPER_COMPACT.size)
    assert whisper_for("personal", tmp_path) is WHISPER_COMPACT          # both present: the edition's own
    assert whisper_for("full", tmp_path) is WHISPER_FULL
