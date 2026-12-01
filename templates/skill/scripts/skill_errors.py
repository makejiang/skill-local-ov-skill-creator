# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0

"""Exceptions shared by client.py and engine.py of a generated skill."""

from __future__ import annotations


class ModelMissingError(RuntimeError):
    """The model (or the converted model) is absent or incomplete."""


class InvalidInputError(ValueError):
    """The request itself is wrong (empty text, unreadable input file, ...)."""
