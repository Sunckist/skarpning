"""Exports restoration models to Core ML.

    scripts/train.sh export [--variant NAME ...] [--weights FILE] [--size WxH]

Without --weights the model is untrained (identity output), which is enough
to measure speed. Models are written to build/models/<variant>.mlpackage.
"""

import argparse
import pathlib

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


def export(variant: str, weights: pathlib.Path | None, width: int, height: int) -> pathlib.Path:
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
    out = ROOT / "build" / "models" / f"{variant}.mlpackage"
    out.parent.mkdir(parents=True, exist_ok=True)
    mlmodel.save(str(out))
    return out


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--variant", action="append", choices=sorted(sharpen_model.VARIANTS))
    parser.add_argument("--weights", type=pathlib.Path)
    parser.add_argument("--size", default="1760x1176", help="input size WxH, both even")
    args = parser.parse_args()

    width, height = (int(v) for v in args.size.lower().split("x"))
    if width % 2 or height % 2:
        parser.error("width and height must be even")
    for variant in args.variant or list(sharpen_model.VARIANTS):
        model = sharpen_model.make(variant)
        path = export(variant, args.weights, width, height)
        gflops = sharpen_model.flops_per_pixel(model) * width * height / 1e9
        print(f"{variant:7} {sharpen_model.parameter_count(model):>8,} params "
              f"{gflops:7.1f} GFLOP/frame -> {path.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
