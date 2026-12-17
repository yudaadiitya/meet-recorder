import json

from meetworker.worker_status import read_status, write_status


def test_write_and_read_status(tmp_path):
    assert read_status(tmp_path) is None
    write_status(tmp_path, "processing")
    raw = json.loads((tmp_path / "worker.json").read_text())
    assert raw["stage"] == "processing" and raw["error"] is None and raw["updated_at"].endswith("+00:00")
    write_status(tmp_path, "failed", error="boom")
    assert read_status(tmp_path)["error"] == "boom"
    assert not list(tmp_path.glob("*.tmp"))
