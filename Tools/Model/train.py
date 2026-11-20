"""Trains the restoration model on pairs from Tools/Dataset.

    scripts/train.sh train [--variant medium] [--steps 60000] [--resume]

Each sample is a crisp reference screen and the H.264 frame a meeting app
would deliver for it, at a smaller size. The sent frame is scaled up to the
reference size here (with a randomly chosen filter, since receiving apps
differ), and the model learns to turn it back into the reference.

Checkpoints are written to build/models/<variant>.pt (latest) and
<variant>-best.pt (best validation PSNR).
"""

import argparse
import json
import math
import pathlib
import random
import time

import numpy as np
import torch
import torch.nn.functional as F
from PIL import Image
from torch.utils.data import DataLoader, Dataset

import sharpen_model

ROOT = pathlib.Path(__file__).resolve().parents[2]


def load_rgb(path: pathlib.Path) -> torch.Tensor:
    """(3, H, W) float tensor in 0...1."""
    array = np.asarray(Image.open(path).convert("RGB"), dtype=np.uint8)
    return torch.from_numpy(array.copy()).permute(2, 0, 1).float() / 255


def upscale(sent: torch.Tensor, size: tuple[int, int], mode: str) -> torch.Tensor:
    """Scales the sent frame to the window size, as the receiving app does.

    Usually up; when the share was sent larger than the window shows it,
    down, with antialiasing like a receiver's scaler.
    """
    return F.interpolate(sent[None], size=size, mode=mode, align_corners=False, antialias=True)[0].clamp(0, 1)


class ScreenPairs(Dataset):
    """Random crops of (upscaled sent frame, reference) pairs."""

    def __init__(self, directory: pathlib.Path, crop: int, crops_per_image: int, validation: bool = False):
        self.references = sorted(directory.glob("*-ref.png"))
        if not self.references:
            raise SystemExit(f"no samples in {directory}; run scripts/train.sh dataset first")
        self.crop = crop
        self.crops_per_image = crops_per_image
        self.validation = validation

    def __len__(self) -> int:
        return len(self.references)

    def __getitem__(self, index: int):
        reference = load_rgb(self.references[index])
        sent = load_rgb(self.references[index].with_name(self.references[index].name.replace("-ref", "-sent")))
        height, width = reference.shape[1:]
        rng = random.Random(index) if self.validation else random
        mode = "bilinear" if self.validation else rng.choice(["bilinear", "bilinear", "bicubic"])
        degraded = upscale(sent, (height, width), mode)

        inputs, targets = [], []
        for _ in range(self.crops_per_image):
            # Prefer crops with content: most screens have empty areas.
            for _attempt in range(8):
                y = rng.randrange(0, (height - self.crop) // 2 + 1) * 2
                x = rng.randrange(0, (width - self.crop) // 2 + 1) * 2
                target = reference[:, y:y + self.crop, x:x + self.crop]
                if target.std() > 0.04:
                    break
            inputs.append(degraded[:, y:y + self.crop, x:x + self.crop])
            targets.append(target)
        return torch.stack(inputs), torch.stack(targets)


def collate(batch):
    inputs = torch.cat([b[0] for b in batch])
    targets = torch.cat([b[1] for b in batch])
    return inputs, targets


# BT.709 luma and chroma, to weigh errors like the eye (and OCR) does.
_YCC = torch.tensor([[0.2126, 0.7152, 0.0722],
                     [-0.1146, -0.3854, 0.5],
                     [0.5, -0.4542, -0.0458]])


def to_ycc(image: torch.Tensor) -> torch.Tensor:
    return torch.einsum("cd,nd...->nc...", _YCC.to(image.device), image)


def loss_fn(output: torch.Tensor, target: torch.Tensor) -> torch.Tensor:
    """Squared error in luma, chroma (weighted lower) and luma gradients.

    Squared error rather than L1: an L1 loss barely moves away from the
    input, since for blurred text on a mostly flat background the median
    target is close to the blurred input itself.
    """
    out, tgt = to_ycc(output), to_ycc(target)
    luma = F.mse_loss(out[:, :1], tgt[:, :1])
    chroma = F.mse_loss(out[:, 1:], tgt[:, 1:])
    # Edges: differences between neighbors in luma, so that soft or
    # misplaced edges cost more than a slightly wrong flat area.
    dx = F.mse_loss(out[:, :1, :, 1:] - out[:, :1, :, :-1], tgt[:, :1, :, 1:] - tgt[:, :1, :, :-1])
    dy = F.mse_loss(out[:, :1, 1:, :] - out[:, :1, :-1, :], tgt[:, :1, 1:, :] - tgt[:, :1, :-1, :])
    return luma + 0.5 * chroma + 0.5 * (dx + dy)


def luma_psnr(a: torch.Tensor, b: torch.Tensor) -> float:
    mse = F.mse_loss(to_ycc(a)[:, :1], to_ycc(b)[:, :1]).item()
    return 10 * math.log10(1 / max(mse, 1e-10))


@torch.no_grad()
def validate(model, loader, device) -> tuple[float, float]:
    model.eval()
    before, after, count = 0.0, 0.0, 0
    for inputs, targets in loader:
        inputs, targets = inputs.to(device), targets.to(device)
        output = model(inputs).clamp(0, 1)
        before += luma_psnr(inputs, targets)
        after += luma_psnr(output, targets)
        count += 1
    model.train()
    return before / count, after / count


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--variant", default="medium", choices=sorted(sharpen_model.VARIANTS))
    parser.add_argument("--data", type=pathlib.Path, default=ROOT / "build" / "dataset")
    parser.add_argument("--steps", type=int, default=60_000)
    parser.add_argument("--batch-images", type=int, default=4)
    parser.add_argument("--crops-per-image", type=int, default=8)
    parser.add_argument("--crop", type=int, default=192)
    parser.add_argument("--lr", type=float, default=1e-3)
    parser.add_argument("--workers", type=int, default=8)
    parser.add_argument("--validate-every", type=int, default=1000)
    parser.add_argument("--resume", action="store_true")
    parser.add_argument("--init", type=pathlib.Path,
                        help="start from these weights (e.g. medium-best.pt) with a fresh schedule, to fine-tune")
    parser.add_argument("--name", help="checkpoint name, by default the variant")
    parser.add_argument("--reset-best", action="store_true",
                        help="when resuming, forget the best validation score (after changing the validation set)")
    args = parser.parse_args()

    device = torch.device("mps" if torch.backends.mps.is_available() else "cpu")
    print(f"device {device}, variant {args.variant}")

    train = ScreenPairs(args.data / "train", args.crop, args.crops_per_image)
    val = ScreenPairs(args.data / "val", 256, 2, validation=True)
    train_loader = DataLoader(train, batch_size=args.batch_images, shuffle=True, num_workers=args.workers,
                              collate_fn=collate, persistent_workers=args.workers > 0, drop_last=True)
    # Persistent: starting new worker processes for every validation leaked
    # file descriptors until "Too many open files" after about 50 of them.
    val_loader = DataLoader(val, batch_size=8, num_workers=min(args.workers, 4), collate_fn=collate,
                            persistent_workers=args.workers > 0)
    print(f"{len(train)} training and {len(val)} validation screens")

    model = sharpen_model.make(args.variant).to(device)
    if args.init:
        model.load_state_dict(torch.load(args.init, map_location=device))
        print(f"starting from {args.init}")
    optimizer = torch.optim.AdamW(model.parameters(), lr=args.lr, weight_decay=1e-4)
    warmup = 1000

    def learning_rate(step: int) -> float:
        if step < warmup:
            return (step + 1) / warmup
        progress = (step - warmup) / max(1, args.steps - warmup)
        return 0.005 + 0.995 * 0.5 * (1 + math.cos(math.pi * min(1.0, progress)))

    scheduler = torch.optim.lr_scheduler.LambdaLR(optimizer, learning_rate)

    models = ROOT / "build" / "models"
    models.mkdir(parents=True, exist_ok=True)
    name = args.name or args.variant
    latest, best_path = models / f"{name}.pt", models / f"{name}-best.pt"
    log_path = models / f"{name}-log.jsonl"
    step, best = 0, -1.0
    if args.resume and latest.exists():
        state = torch.load(latest, map_location=device)
        model.load_state_dict(state["model"])
        optimizer.load_state_dict(state["optimizer"])
        scheduler.load_state_dict(state["scheduler"])
        step, best = state["step"], -1.0 if args.reset_best else state["best"]
        print(f"resumed at step {step}" + ("" if args.reset_best else f", best validation PSNR {best:.2f} dB"))

    started, running = time.time(), 0.0
    while step < args.steps:
        for inputs, targets in train_loader:
            inputs, targets = inputs.to(device, non_blocking=True), targets.to(device, non_blocking=True)
            loss = loss_fn(model(inputs), targets)
            optimizer.zero_grad(set_to_none=True)
            loss.backward()
            torch.nn.utils.clip_grad_norm_(model.parameters(), 1.0)
            optimizer.step()
            scheduler.step()
            step += 1
            running = 0.98 * running + 0.02 * loss.item() if step > 1 else loss.item()

            if step % 200 == 0:
                rate = step / (time.time() - started)
                print(f"step {step}/{args.steps}  loss {running:.6f}  lr {scheduler.get_last_lr()[0]:.2e}  "
                      f"{rate:.1f} steps/s", flush=True)
            if step % args.validate_every == 0 or step == args.steps:
                before, after = validate(model, val_loader, device)
                is_best = after > best
                best = max(best, after)
                print(f"validation: input {before:.3f} dB -> output {after:.3f} dB"
                      f"{'  (best)' if is_best else ''}", flush=True)
                with log_path.open("a") as log:
                    log.write(json.dumps({"step": step, "loss": running, "input_psnr": before,
                                          "output_psnr": after}) + "\n")
                state = {"model": model.state_dict(), "optimizer": optimizer.state_dict(),
                         "scheduler": scheduler.state_dict(), "step": step, "best": best,
                         "variant": args.variant}
                torch.save(state, latest)
                if is_best:
                    torch.save(model.state_dict(), best_path)
            if step >= args.steps:
                break


if __name__ == "__main__":
    main()
