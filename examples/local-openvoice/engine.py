# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0

"""Inference engine of local-openvoice.

Reproduces the "Inference" cells of the source notebook
(notebooks/openvoice/openvoice.ipynb): the PyTorch OpenVoice objects stay in
charge of text/audio pre- and post-processing, and only their expensive
infer / voice_conversion calls are replaced with OpenVINO compiled models.

Two deliberate differences from the notebook (see the SKILL.md "Source and
differences" section): Silero VAD is called directly from the vendored v3.0
files instead of through whisper-timestamped (which needs github.com and
symlinks at run time), and the audio watermark stays off.

Heavy imports (torch, openvino, librosa, ...) stay inside functions.
"""

from __future__ import annotations

import shutil
import sys
import tempfile
import types
from pathlib import Path

from ov_device import openvino_device
from skill_errors import InvalidInputError, ModelMissingError

CKPT_DIR_NAME = "OpenVoice"
IR_DIR_NAME = "OpenVoice-ov-int8"
EN_TTS_IR = "openvoice_en_tts.xml"
ZH_TTS_IR = "openvoice_zh_tts.xml"
CONVERTER_IR = "openvoice_tone_conversion.xml"

VAD_SAMPLE_RATE = 16000
LANGUAGE_NAMES = {"en": "English", "zh": "Chinese"}

_silero_model = None


# --- Silero VAD, called directly (replaces whisper_timestamped) ------------------------


def dilate_segments(segments, num_samples, dilatation_samples):
    """Enlarge each speech segment and merge the overlapping ones, like whisper-timestamped."""
    if dilatation_samples <= 0:
        return [dict(seg) for seg in segments]
    merged = []
    for seg in segments:
        new_seg = {
            "start": max(0, seg["start"] - dilatation_samples),
            "end": min(num_samples, seg["end"] + dilatation_samples),
        }
        if merged and merged[-1]["end"] >= new_seg["start"]:
            merged[-1]["end"] = new_seg["end"]
        else:
            merged.append(new_seg)
    return merged


def _load_silero(vendor_dir):
    global _silero_model
    if _silero_model is not None:
        return _silero_model
    silero_dir = Path(vendor_dir) / "silero_vad"
    if str(silero_dir) not in sys.path:
        sys.path.insert(0, str(silero_dir))
    jit = silero_dir / "files" / "silero_vad.jit"
    if not jit.is_file():
        raise ModelMissingError(f"Silero VAD model is missing from the package: {jit}")
    import utils_vad

    _silero_model = utils_vad.init_jit_model(str(jit))
    return _silero_model


def _install_shims(vendor_dir):
    """Provide the modules openvoice.se_extractor imports at the top, without their weight.

    whisper_timestamped.transcribe: only get_audio_tensor and get_vad_segments are used
    (vad=True); faster_whisper is only used by the unused CUDA-only vad=False path;
    torchaudio is imported at the top of silero's utils_vad.py but never used here.
    """
    import numpy as np
    import torch

    if "torchaudio" not in sys.modules:
        try:
            import torchaudio  # noqa: F401
        except Exception:
            sys.modules["torchaudio"] = types.ModuleType("torchaudio")
    if "faster_whisper" not in sys.modules:
        stub = types.ModuleType("faster_whisper")

        def _unavailable(*args, **kwargs):
            raise RuntimeError("faster-whisper is not part of this skill")

        stub.WhisperModel = _unavailable
        sys.modules["faster_whisper"] = stub
    if "whisper_timestamped" in sys.modules:
        return

    def get_audio_tensor(audio, device="cpu"):
        import librosa

        if isinstance(audio, str):
            audio, _ = librosa.load(audio, sr=VAD_SAMPLE_RATE, mono=True)
        if isinstance(audio, np.ndarray):
            audio = torch.Tensor(audio)
        return audio.to(device)

    def get_vad_segments(
        audio,
        sample_rate=VAD_SAMPLE_RATE,
        output_sample=False,
        min_speech_duration=0.1,
        min_silence_duration=0.1,
        dilatation=0.5,
        method="silero",
    ):
        # _load_silero puts the vendored silero_vad folder on sys.path: it must run first.
        model = _load_silero(vendor_dir)
        import utils_vad

        audio = audio / max(0.1, audio.abs().max())
        segments = utils_vad.get_speech_timestamps(
            audio,
            model,
            sampling_rate=sample_rate,
            min_speech_duration_ms=round(min_speech_duration * 1000),
            min_silence_duration_ms=round(min_silence_duration * 1000),
            return_seconds=False,
        )
        segments = dilate_segments(segments, len(audio), round(dilatation * sample_rate))
        ratio = 1 if output_sample else 1 / sample_rate
        for seg in segments:
            seg["start"] *= ratio
            seg["end"] *= ratio
            if output_sample:
                seg["start"] = round(seg["start"])
                seg["end"] = round(seg["end"])
        return segments

    package = types.ModuleType("whisper_timestamped")
    module = types.ModuleType("whisper_timestamped.transcribe")
    module.get_audio_tensor = get_audio_tensor
    module.get_vad_segments = get_vad_segments
    package.transcribe = module
    sys.modules["whisper_timestamped"] = package
    sys.modules["whisper_timestamped.transcribe"] = module


# --- OpenVINO replacements of the model's expensive calls ------------------------------


def _patched_infer(core, ov_model, device, torch):
    compiled = core.compile_model(ov_model, device)

    def infer_impl(x, x_lengths, sid, noise_scale, length_scale, noise_scale_w):
        ov_output = compiled((x, x_lengths, sid, noise_scale, length_scale, noise_scale_w))
        return (torch.tensor(ov_output[0]),)

    return infer_impl


def _patched_voice_conversion(core, ov_model, device, torch):
    compiled = core.compile_model(ov_model, device)

    def voice_conversion_impl(y, y_lengths, sid_src, sid_tgt, tau):
        ov_output = compiled((y, y_lengths, sid_src, sid_tgt, tau))
        return (torch.tensor(ov_output[0]),)

    return voice_conversion_impl


class _Handle:
    """Everything load() prepared; the per-language speech models load on first use."""

    def __init__(self, ctx, core, torch, device_name):
        self.ctx = ctx
        self.core = core
        self.torch = torch
        self.device_name = device_name
        self.converter = None
        self.default_se = {}
        self._tts = {}

    def tts(self, language):
        if language in self._tts:
            return self._tts[language]
        from openvoice.api import BaseSpeakerTTS

        models_root = Path(self.ctx["models_root"])
        folder = "EN" if language == "en" else "ZH"
        ir_name = EN_TTS_IR if language == "en" else ZH_TTS_IR
        base = models_root / CKPT_DIR_NAME / "checkpoints" / "base_speakers" / folder
        model = BaseSpeakerTTS(base / "config.json", device="cpu")
        model.load_ckpt(base / "checkpoint.pth")
        ov_model = self.core.read_model(str(models_root / IR_DIR_NAME / ir_name))
        model.model.infer = _patched_infer(self.core, ov_model, self.device_name, self.torch)
        self._tts[language] = model
        return model

    def source_se(self, language, style):
        """Tone color embedding of the base speaker (what the converter converts from)."""
        folder = "EN" if language == "en" else "ZH"
        if language == "en":
            name = "en_default_se.pth" if style == "default" else "en_style_se.pth"
        else:
            name = "zh_default_se.pth"
        key = f"{folder}/{name}"
        if key not in self.default_se:
            path = Path(self.ctx["models_root"]) / CKPT_DIR_NAME / "checkpoints" / "base_speakers" / folder / name
            self.default_se[key] = self.torch.load(path, map_location="cpu")
        return self.default_se[key]


def load(ctx):
    vendor_dir = Path(ctx["vendor_dir"])
    openvoice_src = vendor_dir / "openvoice_src"
    if str(openvoice_src) not in sys.path:
        sys.path.insert(0, str(openvoice_src))
    _install_shims(vendor_dir)

    import openvino as ov
    import torch

    from openvoice.api import ToneColorConverter

    core = ov.Core()
    # cpu, gpu (the first GPU), gpu.N; raises InvalidInputError for a device this machine lacks.
    device_name = openvino_device(core, ctx.get("device"))

    models_root = Path(ctx["models_root"])
    ckpt = models_root / CKPT_DIR_NAME / "checkpoints" / "converter"
    handle = _Handle(ctx, core, torch, device_name)
    converter = ToneColorConverter(ckpt / "config.json", device="cpu")
    converter.load_ckpt(ckpt / "checkpoint.pth")
    ov_model = core.read_model(str(models_root / IR_DIR_NAME / CONVERTER_IR))
    converter.model.voice_conversion = _patched_voice_conversion(core, ov_model, device_name, torch)
    handle.converter = converter
    return handle


# --- Run -----------------------------------------------------------------------------------


def _to_wav(source, destination):
    """Decode any supported audio file to a mono wav at its own sample rate.

    pydub (used by OpenVoice) then only ever sees wav, which needs no ffmpeg.
    """
    import librosa
    import soundfile

    try:
        audio, sample_rate = librosa.load(str(source), sr=None, mono=True)
    except Exception as exc:
        raise InvalidInputError(f"Cannot decode the audio file {source}: {exc}") from exc
    if audio.size == 0:
        raise InvalidInputError(f"The audio file has no samples: {source}")
    soundfile.write(str(destination), audio, sample_rate)


def _tone_color(handle, wav_path, work_dir, what):
    import openvoice.se_extractor as se_extractor

    try:
        se, _ = se_extractor.get_se(str(wav_path), handle.converter, target_dir=str(work_dir), vad=True)
    except (AssertionError, NotImplementedError) as exc:
        raise InvalidInputError(f"The {what} is too short or contains no clear speech: {exc}") from exc
    return se


def run(handle, values, ctx):
    import soundfile

    text = values.get("text")
    mode = "text" if text else "convert"
    language = values.get("language") or "zh"
    style = values.get("style") or "default"
    if mode == "text" and language == "zh" and style != "default":
        raise InvalidInputError("Chinese only supports --style default")

    temp_root = Path(ctx["openvino_root"]) / "temp"
    temp_root.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix="openvoice-", dir=str(temp_root)))
    output_path = Path(ctx["output_path"])
    try:
        reference_wav = work / "reference.wav"
        _to_wav(values["reference_audio"], reference_wav)
        target_se = _tone_color(handle, reference_wav, work, "reference audio")

        if mode == "text":
            tts = handle.tts(language)
            source_path = work / "base_speech.wav"
            tts.tts(
                text,
                str(source_path),
                speaker=style if language == "en" else "default",
                language=LANGUAGE_NAMES[language],
                speed=float(values.get("speed") or 1.0),
            )
            source_se = handle.source_se(language, style)
        else:
            source_path = work / "source.wav"
            _to_wav(values["source_audio"], source_path)
            source_se = _tone_color(handle, source_path, work, "source audio")

        handle.converter.convert(
            audio_src_path=str(source_path),
            src_se=source_se,
            tgt_se=target_se,
            output_path=str(output_path),
            tau=float(values.get("tau") if values.get("tau") is not None else 0.3),
        )
        info = soundfile.info(str(output_path))
        result = {
            "mode": mode,
            "sample_rate": int(info.samplerate),
            "duration_s": round(float(info.duration), 2),
        }
        if mode == "text":
            result["language"] = language
            result["style"] = style
        return result
    finally:
        shutil.rmtree(work, ignore_errors=True)
