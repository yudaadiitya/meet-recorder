"""The Anthropic API key for the "API key" summary engine, kept in the login Keychain.

It is written through `security -i` (commands on stdin, so the key never appears in a process list) and read with
`security find-generic-password -w`. An item created by /usr/bin/security trusts it, so the background worker reads
it without a Keychain prompt. The key is never written to a file or printed.
"""

import getpass
import re
import subprocess
from typing import Callable

Run = Callable[..., subprocess.CompletedProcess]
SERVICE = "meetrecorder-anthropic-api-key"
SERVICE_OPENAI = "meetrecorder-openai-api-key"
SECURITY = "/usr/bin/security"
KEY_PATTERN = re.compile(r"^sk-ant-[A-Za-z0-9_-]{10,}$")


def _account() -> str:
    return getpass.getuser()


def _read_service(service: str, run: Run = subprocess.run) -> str | None:
    try:
        out = run([SECURITY, "find-generic-password", "-a", _account(), "-s", service, "-w"],
                  capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.SubprocessError):
        return None
    key = out.stdout.strip()
    return key if out.returncode == 0 and key else None


def _store_service(service: str, key: str, run: Run = subprocess.run) -> None:
    safe_key = key.replace("\\", "\\\\").replace('"', '\\"')
    command = f'add-generic-password -U -a "{_account()}" -s "{service}" -w "{safe_key}"\n'
    out = run([SECURITY, "-i"], input=command, capture_output=True, text=True, timeout=10)
    if out.returncode != 0 or _read_service(service, run) != key:
        raise OSError("gagal menyimpan ke Keychain")


def read_api_key(run: Run = subprocess.run) -> str | None:
    return _read_service(SERVICE, run)


def store_api_key(key: str, run: Run = subprocess.run) -> None:
    key = key.strip()
    if not KEY_PATTERN.match(key):
        raise ValueError("bukan API key Anthropic (harus diawali sk-ant-)")
    _store_service(SERVICE, key, run)


def delete_api_key(run: Run = subprocess.run) -> None:
    run([SECURITY, "delete-generic-password", "-a", _account(), "-s", SERVICE], capture_output=True, text=True, timeout=10)


def read_openai_api_key(run: Run = subprocess.run) -> str | None:
    return _read_service(SERVICE_OPENAI, run)


def store_openai_api_key(key: str, run: Run = subprocess.run) -> None:
    key = key.strip()
    if not key or "\n" in key or "\r" in key:
        raise ValueError("API key tidak valid")
    _store_service(SERVICE_OPENAI, key, run)


def delete_openai_api_key(run: Run = subprocess.run) -> None:
    run([SECURITY, "delete-generic-password", "-a", _account(), "-s", SERVICE_OPENAI], capture_output=True, text=True, timeout=10)
