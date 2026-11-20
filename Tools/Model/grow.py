"""Grows trained weights of a smaller variant into a larger one.

    scripts/train.sh grow --from medium --weights build/models/medium-real2-best.pt \\
        --to large --out build/models/large-init.pt

Training the large variant from scratch did not take off; starting from a
trained medium model it begins where medium is and can only improve. The
smaller model's channels and layers are copied in; the new channels get
tiny random weights (so they can learn, but barely change the output at
first) and the extra layers start as identities, so the grown model
computes almost the same as the smaller one. Train it with --init.
"""

import argparse
import pathlib

import torch
from torch import nn

import sharpen_model

NOISE = 1e-3


def convs(model: sharpen_model.Restorer) -> list[nn.Conv2d]:
    return [m for m in model.body if isinstance(m, nn.Conv2d)]


@torch.no_grad()
def grow(small: sharpen_model.Restorer, large: sharpen_model.Restorer) -> None:
    c = small.head.out_channels

    def copy(target: nn.Conv2d, source: nn.Conv2d, inputs: int | None) -> None:
        nn.init.normal_(target.weight, std=NOISE)
        nn.init.zeros_(target.bias)
        if inputs is None:
            target.weight[: source.out_channels] = source.weight
        else:
            target.weight[: source.out_channels, :inputs] = source.weight
        target.bias[: source.out_channels] = source.bias

    copy(large.head, small.head, None)
    small_body, large_body = convs(small), convs(large)
    for source, target in zip(small_body, large_body):
        copy(target, source, c)
    # Extra layers: identity on the existing channels.
    for target in large_body[len(small_body):]:
        nn.init.normal_(target.weight, std=NOISE)
        nn.init.zeros_(target.bias)
        center = target.kernel_size[0] // 2
        for channel in range(target.out_channels):
            target.weight[channel, channel, center, center] = 1
    # Tail: the existing channels as before, the new ones barely.
    nn.init.normal_(large.tail.weight, std=NOISE)
    large.tail.weight[:, :c] = small.tail.weight
    large.tail.bias.copy_(small.tail.bias)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--from", dest="source", default="medium", choices=sorted(sharpen_model.VARIANTS))
    parser.add_argument("--weights", type=pathlib.Path, required=True)
    parser.add_argument("--to", dest="target", default="large", choices=sorted(sharpen_model.VARIANTS))
    parser.add_argument("--out", type=pathlib.Path, required=True)
    args = parser.parse_args()

    small = sharpen_model.make(args.source)
    small.load_state_dict(torch.load(args.weights, map_location="cpu"))
    large = sharpen_model.make(args.target)
    grow(small, large)

    # How close the grown model is to the original.
    torch.manual_seed(0)
    x = torch.rand(2, 3, 128, 128)
    with torch.no_grad():
        difference = (large(x) - small(x)).abs().max().item()
    torch.save(large.state_dict(), args.out)
    print(f"grew {args.source} into {args.target}: largest output difference {difference:.5f} -> {args.out}")


if __name__ == "__main__":
    main()
