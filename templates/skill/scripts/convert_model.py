# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0

"""Model conversion of @@SKILL_NAME@@, run by download_model_cli.py.

AGENT: this file is written by the agent that runs local-ov-skill-creator,
from the source notebook's conversion cells (PyTorch -> OpenVINO IR, weight
compression, ...). Reproduce the notebook's pipeline faithfully; deviate only
where the repo contract forces it (offline, no interactive widgets).

Contract
--------
convert(models_root, out_dir, report)
    models_root: Path of %USERPROFILE%\\.openvino\\models. The downloaded
        models listed in info.json are in models_root / <dir_name>.
    out_dir: an empty staging directory. Write every converted file there;
        the caller validates convert.required_files in it and renames it to
        models_root / convert.dir_name only when all of them exist.
    report(message, fraction=None): English one-line status; fraction is an
        optional 0..1 completion of the whole conversion (only moves forward).

Heavy imports go inside convert(). Do not print to stdout and do not read
anything from the network: everything needed is downloaded earlier or shipped
in the package.
"""

from __future__ import annotations


def convert(models_root, out_dir, report):
    raise NotImplementedError("convert_model.convert is not implemented yet")
