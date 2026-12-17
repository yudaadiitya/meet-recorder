import fcntl

from conftest import write_meta

from meetworker.cli import BUSY, main


def test_render_reports_busy_while_another_worker_holds_the_lock(cfg, capsys):
    session = write_meta(cfg.ssd_sessions, "s-busy")
    cfg.state_dir.mkdir(parents=True, exist_ok=True)
    with open(cfg.state_dir / "worker.lock", "w") as held:
        fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
        assert main(["render", str(session)], cfg=cfg) == BUSY
    assert "sibuk" in capsys.readouterr().err
