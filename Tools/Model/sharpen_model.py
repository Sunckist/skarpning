"""Restoration network for screen share frames.

A small residual CNN that runs at half resolution (pixel unshuffle) to keep
the cost per frame low enough for real time on the Neural Engine. It predicts
a correction that is added to the input frame.
"""

import torch
from torch import nn

# Candidate sizes, from cheapest to most expensive.
VARIANTS = {
    "tiny": dict(channels=16, blocks=4),
    "small": dict(channels=32, blocks=6),
    "medium": dict(channels=48, blocks=8),
    "large": dict(channels=64, blocks=10),
}


class Restorer(nn.Module):
    def __init__(self, channels: int, blocks: int, unshuffle: int = 2):
        super().__init__()
        packed = 3 * unshuffle * unshuffle
        self.down = nn.PixelUnshuffle(unshuffle)
        self.head = nn.Conv2d(packed, channels, 3, padding=1)
        self.body = nn.Sequential(*[
            layer
            for _ in range(blocks)
            for layer in (nn.Conv2d(channels, channels, 3, padding=1), nn.ReLU(inplace=True))
        ])
        self.tail = nn.Conv2d(channels, packed, 3, padding=1)
        self.up = nn.PixelShuffle(unshuffle)
        # Start as the identity, so training begins from the input frame.
        nn.init.zeros_(self.tail.weight)
        nn.init.zeros_(self.tail.bias)

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        """x: (N, 3, H, W) RGB in 0...1, H and W even."""
        features = torch.relu(self.head(self.down(x)))
        return x + self.up(self.tail(self.body(features)))


def make(variant: str) -> Restorer:
    return Restorer(**VARIANTS[variant])


def parameter_count(model: nn.Module) -> int:
    return sum(p.numel() for p in model.parameters())


def flops_per_pixel(model: Restorer) -> float:
    """Multiply-adds times two per full-resolution output pixel."""
    convs = [m for m in model.modules() if isinstance(m, nn.Conv2d)]
    per_position = sum(m.in_channels * m.out_channels * m.kernel_size[0] * m.kernel_size[1] for m in convs)
    return 2 * per_position / 4  # convolutions run at half resolution in each direction
