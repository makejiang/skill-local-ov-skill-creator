# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0

"""Model conversion of local-openvoice, run by download_model_cli.py.

Reproduces the "Convert models to OpenVINO IR" cells of the source notebook
(notebooks/openvoice/openvoice.ipynb): BaseSpeakerTTS (English, Chinese) and
ToneColorConverter are wrapped so their custom infer/voice_conversion entry
points become forward(), converted with ov.convert_model and compressed with
nncf.compress_weights (default settings).

convert(models_root, out_dir, report): see the contract in the creator's
templates. Heavy imports stay inside the functions.
"""

from __future__ import annotations

import sys
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parent
OPENVOICE_SRC = SCRIPTS_DIR / "vendor" / "openvoice_src"
CHECKPOINTS_DIR_NAME = "OpenVoice"

EN_TTS_IR = "openvoice_en_tts.xml"
ZH_TTS_IR = "openvoice_zh_tts.xml"
CONVERTER_IR = "openvoice_tone_conversion.xml"


def _make_wrappers(torch):
    """The notebook's wrapper modules (defined here so torch is imported lazily)."""

    class OVOpenVoiceBase(torch.nn.Module):
        def __init__(self, voice_model):
            super().__init__()
            self.voice_model = voice_model
            for par in voice_model.model.parameters():
                par.requires_grad = False

    class OVOpenVoiceTTS(OVOpenVoiceBase):
        def get_example_input(self):
            stn_tst = self.voice_model.get_text("this is original text", self.voice_model.hps, False)
            x_tst = stn_tst.unsqueeze(0)
            x_tst_lengths = torch.LongTensor([stn_tst.size(0)])
            speaker_id = torch.LongTensor([1])
            noise_scale = torch.tensor(0.667)
            length_scale = torch.tensor(1.0)
            noise_scale_w = torch.tensor(0.6)
            return (x_tst, x_tst_lengths, speaker_id, noise_scale, length_scale, noise_scale_w)

        def forward(self, x, x_lengths, sid, noise_scale, length_scale, noise_scale_w):
            return self.voice_model.model.infer(x, x_lengths, sid, noise_scale, length_scale, noise_scale_w)

    class OVOpenVoiceConverter(OVOpenVoiceBase):
        def get_example_input(self):
            y = torch.randn([1, 513, 238], dtype=torch.float32)
            y_lengths = torch.LongTensor([y.size(-1)])
            target_se = torch.randn(*(1, 256, 1))
            source_se = torch.randn(*(1, 256, 1))
            tau = torch.tensor(0.3)
            return (y, y_lengths, source_se, target_se, tau)

        def forward(self, y, y_lengths, sid_src, sid_tgt, tau):
            return self.voice_model.model.voice_conversion(y, y_lengths, sid_src, sid_tgt, tau)

    return OVOpenVoiceTTS, OVOpenVoiceConverter


def convert(models_root, out_dir, report):
    models_root = Path(models_root)
    out_dir = Path(out_dir)
    if str(OPENVOICE_SRC) not in sys.path:
        sys.path.insert(0, str(OPENVOICE_SRC))

    report("Loading PyTorch OpenVoice models", 0.02)
    import nncf
    import openvino as ov
    import torch

    from openvoice.api import BaseSpeakerTTS, ToneColorConverter

    ckpt = models_root / CHECKPOINTS_DIR_NAME / "checkpoints"
    OVOpenVoiceTTS, OVOpenVoiceConverter = _make_wrappers(torch)

    en_tts = BaseSpeakerTTS(ckpt / "base_speakers" / "EN" / "config.json", device="cpu")
    en_tts.load_ckpt(ckpt / "base_speakers" / "EN" / "checkpoint.pth")
    zh_tts = BaseSpeakerTTS(ckpt / "base_speakers" / "ZH" / "config.json", device="cpu")
    zh_tts.load_ckpt(ckpt / "base_speakers" / "ZH" / "checkpoint.pth")
    converter = ToneColorConverter(ckpt / "converter" / "config.json", device="cpu")
    converter.load_ckpt(ckpt / "converter" / "checkpoint.pth")

    jobs = [
        ("English speech model", OVOpenVoiceTTS(en_tts), EN_TTS_IR),
        ("tone color converter", OVOpenVoiceConverter(converter), CONVERTER_IR),
        ("Chinese speech model", OVOpenVoiceTTS(zh_tts), ZH_TTS_IR),
    ]
    for index, (label, module, file_name) in enumerate(jobs):
        base = 0.1 + 0.9 * index / len(jobs)
        report(f"Converting the {label} to OpenVINO", base)
        ov_model = ov.convert_model(module, example_input=module.get_example_input())
        report(f"Compressing the weights of the {label}", base + 0.9 / len(jobs) * 0.6)
        ov_model = nncf.compress_weights(ov_model)
        ov.save_model(ov_model, str(out_dir / file_name))
        report(f"Saved the {label}", 0.1 + 0.9 * (index + 1) / len(jobs))
