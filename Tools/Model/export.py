"""Exports restoration models to Core ML.

    scripts/train.sh export [--variant NAME ...] [--weights FILE] [--size WxH] [--name NAME]
                            [--quantize w8|w8a8]

Without --weights the model is untrained (identity output), which is enough
to measure speed. Models are written to build/models/<name>.mlpackage, by
default named after the variant.

The app and the evaluation tool run the model in square tiles, so a trained
model is exported with a tile size, e.g. --size 512x512.

--quantize w8 stores the weights as 8-bit integers; w8a8 also quantizes
the activations, calibrated on crops of real pairs (build/dataset/real), so
that the Neural Engine can compute in 8 bits.
"""

import argparse
import pathlib
import shutil

import coremltools as ct
import torch
from torch import nn

import sharpen_model

ROOT = pathlib.Path(__file__).resolve().parents[2]


class ImageWrapper(nn.Module):
    """Maps Core ML image I/O (0...255) to the model's 0...1 range."""

    def __init__(self, model: nn.Module):
        super().__init__()
        self.model = model

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        return torch.clamp(self.model(x), 0, 1) * 255


def export(variant: str, weights: pathlib.Path | None, width: int, height: int, name: str,
           quantize: str = "none") -> pathlib.Path:
    model = sharpen_model.make(variant)
    if weights:
        model.load_state_dict(torch.load(weights, map_location="cpu"))
    model.eval()

    example = torch.rand(1, 3, height, width)
    traced = torch.jit.trace(ImageWrapper(model).eval(), example)
    mlmodel = ct.convert(
        traced,
        inputs=[ct.ImageType(name="input", shape=example.shape, scale=1 / 255,
                             color_layout=ct.colorlayout.RGB)],
        outputs=[ct.ImageType(name="output", color_layout=ct.colorlayout.RGB)],
        convert_to="mlprogram",
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=ct.target.macOS14,
    )
    if quantize != "none":
        mlmodel = quantized(mlmodel, quantize, width, height)
    out = ROOT / "build" / "models" / f"{name}.mlpackage"
    out.parent.mkdir(parents=True, exist_ok=True)
    # Replace the package in one step: the app may be watching it and must
    # never load a half-written one.
    staging = out.with_name(f"{name}.new.mlpackage")
    shutil.rmtree(staging, ignore_errors=True)
    mlmodel.save(str(staging))
    previous = out.with_name(f"{name}.old.mlpackage")
    shutil.rmtree(previous, ignore_errors=True)
    if out.exists():
        out.rename(previous)
    staging.rename(out)
    shutil.rmtree(previous, ignore_errors=True)
    return out


def calibration_samples(width: int, height: int, count: int = 24) -> list[dict]:
    """Crops of the receiver's side of real pairs, as Core ML inputs."""
    from PIL import Image
    files = sorted((ROOT / "build" / "dataset" / "real" / "train").glob("*-sent.png"))
    if not files:
        raise SystemExit("no real pairs for calibration; run scripts/train.sh real-pairs first")
    samples = []
    for index in range(count):
        image = Image.open(files[index * len(files) // count]).convert("RGB")
        left = max(0, (image.width - width) // 2)
        top = max(0, (image.height - height) // 2)
        crop = image.crop((left, top, left + width, top + height))
        samples.append({"input": crop})
    return samples


def quantized(mlmodel, mode: str, width: int, height: int):
    import coremltools.optimize.coreml as optimize
    if mode == "w8a8":
        from coremltools.optimize.coreml.experimental import (OpActivationLinearQuantizerConfig,
                                                              linear_quantize_activations)
        config = optimize.OptimizationConfig(global_config=OpActivationLinearQuantizerConfig(mode="linear_symmetric"))
        mlmodel = linear_quantize_activations(mlmodel, config, calibration_samples(width, height))
    config = optimize.OptimizationConfig(global_config=optimize.OpLinearQuantizerConfig(mode="linear_symmetric",
                                                                                        dtype="int8"))
    return optimize.linear_quantize_weights(mlmodel, config)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--variant", action="append", choices=sorted(sharpen_model.VARIANTS))
    parser.add_argument("--weights", type=pathlib.Path)
    parser.add_argument("--size", default="1760x1176", help="input size WxH, both even")
    parser.add_argument("--name", help="output name (one variant only)")
    parser.add_argument("--quantize", choices=["none", "w8", "w8a8"], default="none")
    args = parser.parse_args()

    width, height = (int(v) for v in args.size.lower().split("x"))
    if width % 2 or height % 2:
        parser.error("width and height must be even")
    variants = args.variant or list(sharpen_model.VARIANTS)
    if args.name and len(variants) > 1:
        parser.error("--name needs a single --variant")
    for variant in variants:
        model = sharpen_model.make(variant)
        path = export(variant, args.weights, width, height, args.name or variant, args.quantize)
        gflops = sharpen_model.flops_per_pixel(model) * width * height / 1e9
        print(f"{variant:7} {sharpen_model.parameter_count(model):>8,} params "
              f"{gflops:7.1f} GFLOP/frame -> {path.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
