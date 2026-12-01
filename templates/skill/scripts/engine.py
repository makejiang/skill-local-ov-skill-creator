# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0

"""Inference engine of @@SKILL_NAME@@.

AGENT: this file is written by the agent that runs local-ov-skill-creator,
from the source notebook's inference cells. client.py owns everything else
(arguments, validation, progress, status output); do not touch stdout here.

Contract
--------
load(ctx) -> handle
    Load the models from ctx["models_root"] and return anything run() needs.
    Heavy imports (torch, openvino, ...) go INSIDE this function, never at
    module level, so the host-side unit tests can import the module.

run(handle, values, ctx) -> dict
    ``values`` maps each params[].name of skill_spec.json to its parsed value.
    When the skill's output is a file, write it to ctx["output_path"]. Return a
    dict of extra fields for the terminal ``result`` (client.py adds the output
    path under output.result_key, plus device and timing).
    Raise skill_errors.InvalidInputError for a bad request and
    skill_errors.ModelMissingError for missing model files.

ctx keys: models_root, skill_root, scripts_dir, vendor_dir, openvino_root,
output_path (Path or None), device (the device param's value: cpu, gpu,
gpu.N or npu, or None), log(message).

Turn ctx["device"] into the OpenVINO device name with
ov_device.openvino_device(core, ctx["device"]): it maps gpu to the first GPU
and raises InvalidInputError for a device this machine does not have.
"""

from __future__ import annotations


def load(ctx):
    raise NotImplementedError("engine.load is not implemented yet")


def run(handle, values, ctx):
    raise NotImplementedError("engine.run is not implemented yet")
