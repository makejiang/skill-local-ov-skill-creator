# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0

"""Map the --device value to an OpenVINO device name of this machine.

client.py accepts cpu, gpu, gpu.N and npu (lowercase). OpenVINO lists one GPU
as "GPU" and several as "GPU.0", "GPU.1", ...; "gpu" means the first one.
Standard library only, so the host-side unit tests can import it.
"""

from __future__ import annotations

import re
from typing import Iterable

from skill_errors import InvalidInputError


def resolve_device(requested: str | None, available: Iterable[str]) -> str:
    """OpenVINO name for ``requested`` among ``available`` (e.g. core.available_devices)."""
    devices = [str(d) for d in available]
    value = str(requested or "cpu").strip().lower()
    match = re.fullmatch(r"(cpu|gpu|npu)(?:\.(\d+))?", value)
    if not match:
        raise InvalidInputError(f"Unknown device {requested!r}")
    family, index = match.group(1).upper(), match.group(2)
    if index is None:
        candidates = [family, f"{family}.0"]
    else:
        # A lone GPU is listed as "GPU"; it is also gpu.0.
        candidates = [f"{family}.{index}"] + ([family] if index == "0" else [])
    for name in candidates:
        if name in devices:
            return name
    raise InvalidInputError(
        f"Device {value} is not available on this machine; available: {', '.join(d.lower() for d in devices) or 'none'}"
    )


def openvino_device(core, requested: str | None) -> str:
    """resolve_device() against an openvino.Core()."""
    return resolve_device(requested, core.available_devices)
