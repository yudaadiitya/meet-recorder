"""The "MeetRecorder" folder in the user's own Lark Drive: meeting docs go there instead of the Drive root.

The folder token is remembered in `<state>/lark-folder.json` and checked before use (the user may delete or
rename it); a folder with that name that already exists is reused rather than duplicated.
"""

import json
import subprocess
from pathlib import Path

from meetworker.lark import LarkError, Run, lark

FOLDER_NAME = "MeetRecorder"
FILENAME = "lark-folder.json"
DOC_PREFIXES = ("[Meeting] ", "Catatan meeting ")


def load_folder(state_dir: Path) -> dict | None:
    try:
        return json.loads((state_dir / FILENAME).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None


def _root_token(lark_bin: str, run: Run) -> str:
    return lark(lark_bin, ["api", "GET", "/open-apis/drive/explorer/v2/root_folder/meta", "--as", "user"], run=run)["token"]


def _list(lark_bin: str, folder_token: str, run: Run) -> list[dict]:
    files, token = [], None
    while True:
        params = {"folder_token": folder_token, "page_size": 200} | ({"page_token": token} if token else {})
        data = lark(lark_bin, ["api", "GET", "/open-apis/drive/v1/files", "--as", "user", "--params", json.dumps(params)], run=run)
        files += data.get("files") or []
        if not data.get("has_more"):
            return files
        token = data.get("next_page_token")


def ensure_folder(lark_bin: str, state_dir: Path, run: Run = subprocess.run) -> dict:
    """{token, url, name} of the MeetRecorder folder at the Drive root (created on first use)."""
    root = _root_token(lark_bin, run)
    folders = [f for f in _list(lark_bin, root, run) if f.get("type") == "folder"]
    saved = load_folder(state_dir)
    match = next((f for f in folders if saved and f.get("token") == saved.get("token")), None) \
        or next((f for f in folders if f.get("name") == FOLDER_NAME), None)
    if match:
        folder = {"token": match["token"], "url": match.get("url") or (saved or {}).get("url", ""), "name": match.get("name", FOLDER_NAME)}
    else:
        created = lark(lark_bin, ["api", "POST", "/open-apis/drive/v1/files/create_folder", "--as", "user",
                                  "--data", json.dumps({"name": FOLDER_NAME, "folder_token": root})], run=run)
        folder = {"token": created["token"], "url": created.get("url", ""), "name": FOLDER_NAME}
    state_dir.mkdir(parents=True, exist_ok=True)
    (state_dir / FILENAME).write_text(json.dumps(folder, ensure_ascii=False, indent=2), encoding="utf-8")
    return folder


def doc_files_in_root(lark_bin: str, run: Run = subprocess.run) -> list[dict]:
    """MeetRecorder docs still lying at the Drive root (made before the folder existed)."""
    return [f for f in _list(lark_bin, _root_token(lark_bin, run), run)
            if f.get("type") == "docx" and str(f.get("name", "")).startswith(DOC_PREFIXES)]


def move_docs(lark_bin: str, docs: list[dict], folder_token: str, run: Run = subprocess.run) -> list[str]:
    moved = []
    for doc in docs:
        try:
            lark(lark_bin, ["api", "POST", f"/open-apis/drive/v1/files/{doc['token']}/move", "--as", "user",
                            "--data", json.dumps({"type": "docx", "folder_token": folder_token})], run=run)
            moved.append(doc["token"])
        except LarkError:
            continue
    return moved
