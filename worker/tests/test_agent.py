import plistlib
import subprocess
from pathlib import Path

from meetworker.agent import LABEL, agent_status, install_agent, uninstall_agent


class Launchctl:
    def __init__(self, loaded=()):
        self.calls, self.loaded = [], set(loaded)

    def __call__(self, cmd, capture_output=True, text=True, timeout=None):
        self.calls.append(cmd)
        verb = cmd[1]
        if verb == "bootstrap":
            self.loaded.add(LABEL)
        if verb == "bootout":
            self.loaded.discard(cmd[2].split("/")[-1])
            return subprocess.CompletedProcess(cmd, 0 if LABEL in self.loaded else 3, stdout="", stderr="")
        if verb == "print":
            return subprocess.CompletedProcess(cmd, 0 if cmd[2].split("/")[-1] in self.loaded else 113, stdout="", stderr="")
        return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")


def test_install_writes_a_plist_with_this_users_paths_and_loads_it(tmp_path):
    run = Launchctl()
    agents = tmp_path / "LaunchAgents"
    plist = install_agent(uv="/opt/homebrew/bin/uv", project=tmp_path / "App/worker", venv=tmp_path / "state/venv",
                          agents_dir=agents, log=tmp_path / "Logs/worker.log", uid=501, run=run)
    data = plistlib.loads(plist.read_bytes())
    assert plist == agents / f"{LABEL}.plist" and data["Label"] == LABEL
    assert data["ProgramArguments"] == ["/opt/homebrew/bin/uv", "run", "--quiet", "--project",
                                        str(tmp_path / "App/worker"), "meetworker", "run-once"]
    assert data["EnvironmentVariables"]["UV_PROJECT_ENVIRONMENT"] == str(tmp_path / "state/venv")
    assert "/opt/homebrew/bin" in data["EnvironmentVariables"]["PATH"] and data["StartInterval"] == 60
    assert data["StandardOutPath"] == str(tmp_path / "Logs/worker.log") and (tmp_path / "Logs").is_dir()
    assert [c[1] for c in run.calls] == ["bootout", "bootstrap"] and run.calls[1][2:] == ["gui/501", str(plist)]
    assert agent_status(agents, uid=501, run=run) == {"installed": True, "loaded": True, "label": LABEL}


def test_install_twice_replaces_the_loaded_agent_and_dev_checkout_needs_no_venv(tmp_path):
    run = Launchctl()
    agents = tmp_path / "LaunchAgents"
    for _ in range(2):
        plist = install_agent("/usr/local/bin/uv", tmp_path / "w", None, agents, tmp_path / "w.log", 501, run)
    assert "UV_PROJECT_ENVIRONMENT" not in plistlib.loads(plist.read_bytes())["EnvironmentVariables"]
    assert [c[1] for c in run.calls] == ["bootout", "bootstrap", "bootout", "bootstrap"]


def test_uninstall_and_status_including_a_hand_made_agent(tmp_path):
    run = Launchctl()
    agents = tmp_path / "LaunchAgents"
    install_agent("/opt/homebrew/bin/uv", tmp_path / "w", None, agents, tmp_path / "w.log", 501, run)
    uninstall_agent(agents, 501, run)
    assert not (agents / f"{LABEL}.plist").exists()
    assert agent_status(agents, 501, run) == {"installed": False, "loaded": False, "label": LABEL}
    hand_made = Launchctl(loaded=["com.example.worker"])
    agents.mkdir(exist_ok=True)
    (agents / "com.example.worker.plist").write_bytes(plistlib.dumps({
        "Label": "com.example.worker", "ProgramArguments": ["/opt/homebrew/bin/uv", "run", "meetworker", "run-once"]}))
    (agents / "com.other.plist").write_bytes(plistlib.dumps({"Label": "com.other", "ProgramArguments": ["/bin/ls"]}))
    assert agent_status(agents, 501, hand_made) == {"installed": True, "loaded": True, "label": "com.example.worker"}
    assert isinstance(Path(agents), Path)


def test_personal_edition_reaches_the_background_worker(tmp_path):
    plist = install_agent("/opt/homebrew/bin/uv", tmp_path / "w", None, tmp_path / "agents", tmp_path / "w.log", 501,
                          Launchctl(), edition="personal")
    assert plistlib.loads(plist.read_bytes())["EnvironmentVariables"]["MEETREC_EDITION"] == "personal"
