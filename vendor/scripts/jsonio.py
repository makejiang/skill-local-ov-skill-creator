# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0

"""JSON Lines status output shared by the skills' long-running tools.

Every line written to stdout is one JSON object. ``running`` lines may repeat;
the last line of a run is always a terminal ``success`` or ``error`` line.
"""

from __future__ import annotations

import json
import os
import re
import sys
import time
from typing import Any

STATUS_RUNNING = "running"
STATUS_SUCCESS = "success"
STATUS_ERROR = "error"

# Process exit codes shared by every tool.
EXIT_OK = 0
EXIT_ERROR = 1
EXIT_INVALID_ARGS = 2
EXIT_CANCELLED = 130

# Stable error codes.
INVALID_ARGS = "INVALID_ARGS"
VENV_MISSING = "VENV_MISSING"
MODEL_MISSING = "MODEL_MISSING"
DOWNLOAD_FAILED = "DOWNLOAD_FAILED"
GENERATION_FAILED = "GENERATION_FAILED"
REQUEST_FAILED = "REQUEST_FAILED"
CAPTURE_FAILED = "CAPTURE_FAILED"
ALREADY_RUNNING = "ALREADY_RUNNING"
CANCELLED = "CANCELLED"


def configure_stdout() -> None:
    reconfigure = getattr(sys.stdout, "reconfigure", None)
    if callable(reconfigure):
        try:
            reconfigure(encoding="utf-8")
        except Exception:
            pass


# When set (by a launcher running in background mode), every status is also
# merged into this JSON file, which the skill's status.ps1 renders as one line
# of text progress.
STATUS_FILE_ENV = "OPENVINO_SKILL_STATUS_FILE"
_MIRRORED_KEYS = ("tool", "status", "stage", "progress", "message", "result", "error")
# Raw progress data a `running` status may carry (status file only, not stdout).
# Every `running` status rewrites all of them, so a key it omits is cleared.
PROGRESS_DATA_KEYS = (
    "step_name",
    "step",
    "steps",
    "step_elapsed_s",
    "done_bytes",
    "total_bytes",
    "speed_bps",
    "eta_s",
)


def _mirror(payload: dict[str, Any], data: dict[str, Any] | None = None) -> None:
    path = os.environ.get(STATUS_FILE_ENV)
    if not path:
        return
    state: dict[str, Any] = {}
    try:
        with open(path, encoding="utf-8-sig") as stream:
            loaded = json.load(stream)
        if isinstance(loaded, dict):
            state = loaded
    except (OSError, ValueError):
        pass
    for key in _MIRRORED_KEYS:
        if key in payload:
            state[key] = payload[key]
    if data is not None:
        for key in PROGRESS_DATA_KEYS:
            state[key] = data.get(key)
    state["updated_at"] = time.strftime("%Y-%m-%dT%H:%M:%S")
    tmp = f"{path}.{os.getpid()}.tmp"
    data = json.dumps(state, ensure_ascii=False)
    # status.ps1 may be reading the file at this instant, which makes
    # the replace fail on Windows; retry briefly rather than drop the update.
    for _ in range(10):
        try:
            with open(tmp, "w", encoding="utf-8") as stream:
                stream.write(data)
            os.replace(tmp, path)
            return
        except OSError:
            time.sleep(0.05)


# Optional stream for the JSON lines. A tool that temporarily redirects
# sys.stdout (to keep a noisy third-party library off the protocol stream) pins
# the real stream here so statuses, including those from a heartbeat thread,
# still reach the host.
_output_stream: Any = None


def set_output_stream(stream: Any) -> None:
    """Write JSON lines to ``stream`` instead of sys.stdout; None restores sys.stdout."""
    global _output_stream
    _output_stream = stream


def _emit(payload: dict[str, Any], data: dict[str, Any] | None = None) -> None:
    _mirror(payload, data)
    stream = _output_stream if _output_stream is not None else sys.stdout
    stream.write(json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + "\n")
    stream.flush()


def running(
    tool: str,
    message: str,
    stage: str | None = None,
    progress: float | None = None,
    data: dict[str, Any] | None = None,
) -> None:
    """Emit a `running` status; `data` holds raw progress (PROGRESS_DATA_KEYS)."""
    payload: dict[str, Any] = {"tool": tool, "status": STATUS_RUNNING}
    if stage:
        payload["stage"] = stage
    payload["progress"] = None if progress is None else round(float(progress), 1)
    payload["message"] = message
    _emit(payload, data if data is not None else {})


def success(tool: str, message: str, result: dict[str, Any] | None = None) -> None:
    payload: dict[str, Any] = {
        "tool": tool,
        "status": STATUS_SUCCESS,
        "progress": 100,
        "message": message,
    }
    if result is not None:
        payload["result"] = result
    _emit(payload)


# Credentials embedded in a URL (``scheme://user:password@host``), as library
# exceptions quote proxy/index URLs verbatim. Only the password is masked.
_URL_CREDENTIALS_RX = re.compile(r"([A-Za-z][A-Za-z0-9+.\-]*://[^/\s:@]+):[^/\s@]+@")


def redact_secrets(text: str) -> str:
    """Mask ``user:password@`` credentials in URLs; other text is unchanged."""
    if not isinstance(text, str) or "@" not in text:
        return text
    return _URL_CREDENTIALS_RX.sub(lambda m: m.group(1) + ":***@", text)


def error(tool: str, code: str, message: str, detail: str = "") -> None:
    message = redact_secrets(message)
    detail = redact_secrets(detail)
    _emit(
        {
            "tool": tool,
            "status": STATUS_ERROR,
            "message": message,
            "error": {"code": code, "detail": detail or message},
        }
    )


class Throttle:
    """Allow an action at most once per ``interval`` seconds."""

    def __init__(self, interval: float = 1.0) -> None:
        self.interval = interval
        self._last: float | None = None

    def ready(self, now: float | None = None) -> bool:
        now = time.monotonic() if now is None else now
        if self._last is None or (now - self._last) >= self.interval:
            self._last = now
            return True
        return False
