"""Turns screenshots of a real screen share into training pairs.

    scripts/train.sh real-pairs [--input testdata/pairs] [--out build/dataset/real]

Each screenshot shows both the shared window (the sender's crisp original)
and the receiving meeting window that displays the share, side by side on
the same screen. The script finds the same details in both with SIFT,
estimates the scale and offset between them, and cuts out matching crops:
the receiver's view as input (<name>-sent.png) and the sender's original,
scaled to the same size, as the reference (<name>-ref.png). Screenshots
where the two did not show the same content (the receiver lags behind) or
where no consistent match is found are skipped.

The smaller of the two views is taken to be the receiver's. When the
meeting app shows the share larger than the shared window, it is the other
way around, and there is no crisp original at the receiver's size either,
so those screenshots are skipped too: they are recognized by the supposed
receiver's view being about as sharp as the sender's or sharper.

Pairs whose name sorts last (about one in eight) go to <out>/val, the rest
to <out>/train, so that a few real shares are only used for evaluation.

    scripts/train.sh real-pairs --mix [--repeat 10]

instead builds build/dataset/mixed for fine-tuning: the synthetic training
screens plus the real training pairs, each linked --repeat times so that
they make up a fair share, and the real validation pairs as validation.
"""

import argparse
import os
import pathlib
import shutil

import cv2
import numpy as np

ROOT = pathlib.Path(__file__).resolve().parents[2]


def match_regions(gray: np.ndarray):
    """Similarity transform from the receiver's view to the sender's window.

    Matches SIFT features of the image against themselves (excluding the
    feature itself), keeps pairs that are far apart, and fits a scale +
    translation with RANSAC. Returns (matrix, inlier points in the
    receiver's view) or None.
    """
    sift = cv2.SIFT_create(nfeatures=20000)
    keypoints, descriptors = sift.detectAndCompute(gray, None)
    if descriptors is None or len(keypoints) < 50:
        return None
    matcher = cv2.BFMatcher(cv2.NORM_L2)
    matches = matcher.knnMatch(descriptors, descriptors, k=3)
    left, right = [], []
    for candidates in matches:
        # The first candidate is the feature itself.
        others = [m for m in candidates if m.trainIdx != m.queryIdx]
        if len(others) < 2 or others[0].distance > 0.8 * others[1].distance:
            continue
        a = keypoints[others[0].queryIdx].pt
        b = keypoints[others[0].trainIdx].pt
        if abs(a[0] - b[0]) < 200:
            continue
        # Ordered left to right; which side is the receiver follows from
        # the scale below.
        l, r = (a, b) if a[0] < b[0] else (b, a)
        left.append(l)
        right.append(r)
    if len(left) < 30:
        return None
    left, right = np.float32(left), np.float32(right)
    matrix, inliers = cv2.estimateAffinePartial2D(left, right, method=cv2.RANSAC, ransacReprojThreshold=2.0,
                                                  maxIters=5000, confidence=0.999)
    if matrix is None or inliers.sum() < 40:
        return None
    inliers = inliers.ravel().astype(bool)
    scale = float(np.hypot(matrix[0, 0], matrix[1, 0]))
    if scale >= 1:
        # Left is the smaller view: the receiver.
        return matrix, left[inliers]
    # Right is the receiver: invert.
    inverse = cv2.invertAffineTransform(matrix)
    return inverse, right[inliers]


def make_pair(image: np.ndarray, matrix: np.ndarray, points: np.ndarray, margin: int = 24):
    """Receiver crop and the matching sender crop, scaled to the same size."""
    x0, y0 = points.min(axis=0)
    x1, y1 = points.max(axis=0)
    x0, y0 = int(x0) + margin, int(y0) + margin
    x1, y1 = int(x1) - margin, int(y1) - margin
    if x1 - x0 < 256 or y1 - y0 < 256:
        return None
    # Even sizes, like the trainer expects.
    x1 -= (x1 - x0) % 2
    y1 -= (y1 - y0) % 2
    receiver = image[y0:y1, x0:x1]
    # The sender crop, sampled at the receiver's pixel grid: warp the
    # screenshot with the receiver -> sender transform. INTER_AREA is not
    # available for warps, so first blur by the scale to avoid aliasing.
    scale = float(np.hypot(matrix[0, 0], matrix[1, 0]))
    sigma = max(0.0, 0.5 * (scale - 1))
    source = cv2.GaussianBlur(image, (0, 0), sigma) if sigma > 0.1 else image
    shift = np.float32([[1, 0, x0], [0, 1, y0]])
    full = np.vstack([matrix, [0, 0, 1]]) @ np.vstack([shift, [0, 0, 1]])
    sender = cv2.warpAffine(source, full[:2], (x1 - x0, y1 - y0), flags=cv2.INTER_CUBIC | cv2.WARP_INVERSE_MAP,
                            borderMode=cv2.BORDER_REPLICATE)
    return receiver, sender, scale


def sharpness(image: np.ndarray) -> float:
    """Mean absolute Laplacian of the luma: higher for crisper edges."""
    gray = cv2.cvtColor(image, cv2.COLOR_BGR2GRAY).astype(np.float32)
    return float(np.abs(cv2.Laplacian(gray, cv2.CV_32F)).mean())


def psnr(a: np.ndarray, b: np.ndarray) -> float:
    mse = np.mean((a.astype(np.float32) - b.astype(np.float32)) ** 2)
    return 10 * np.log10(255 ** 2 / max(mse, 1e-6))


def build_mix(real: pathlib.Path, repeat: int) -> None:
    dataset = ROOT / "build" / "dataset"
    mixed = dataset / "mixed"
    shutil.rmtree(mixed, ignore_errors=True)
    (mixed / "train").mkdir(parents=True)
    for path in (dataset / "train").glob("*.png"):
        os.symlink(path, mixed / "train" / path.name)
    pairs = sorted((real / "train").glob("*-ref.png"))
    for path in pairs:
        stem = path.name[: -len("-ref.png")]
        for copy in range(repeat):
            for kind in ("ref", "sent"):
                os.symlink(real / "train" / f"{stem}-{kind}.png", mixed / "train" / f"{stem}-{copy}-{kind}.png")
    os.symlink(real / "val", mixed / "val")
    synthetic = len(list((dataset / "train").glob("*-ref.png")))
    print(f"{mixed}: {synthetic} synthetic screens and {len(pairs)} real pairs x {repeat}, "
          f"validation on {len(list((real / 'val').glob('*-ref.png')))} real pairs")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--input", type=pathlib.Path, default=ROOT / "testdata" / "pairs")
    parser.add_argument("--out", type=pathlib.Path, default=ROOT / "build" / "dataset" / "real")
    parser.add_argument("--min-psnr", type=float, default=22.0,
                        help="skip pairs that differ more than this (receiver behind the sender)")
    parser.add_argument("--max-sharpness", type=float, default=0.87,
                        help="skip pairs whose input is at least this sharp relative to the reference "
                             "(the share is shown larger than the shared window); 0.31-0.79 for real "
                             "receiver views, 0.95-2.45 for swapped ones")
    parser.add_argument("--mix", action="store_true", help="build build/dataset/mixed from existing pairs")
    parser.add_argument("--repeat", type=int, default=10)
    args = parser.parse_args()

    if args.mix:
        build_mix(args.out, args.repeat)
        return

    files = sorted(p for p in args.input.glob("*.png") if p.stem != "test")
    for split in ("train", "val"):
        # Start over, so that pairs skipped this time do not linger.
        shutil.rmtree(args.out / split, ignore_errors=True)
        (args.out / split).mkdir(parents=True)
    kept = 0
    for index, path in enumerate(files):
        image = cv2.imread(str(path), cv2.IMREAD_COLOR)
        gray = cv2.cvtColor(image, cv2.COLOR_BGR2GRAY)
        match = match_regions(gray)
        if match is None:
            print(f"{path.name}: no match")
            continue
        matrix, points = match
        pair = make_pair(image, matrix, points)
        if pair is None:
            print(f"{path.name}: matched area too small")
            continue
        receiver, sender, scale = pair
        relative = sharpness(receiver) / sharpness(sender)
        if relative >= args.max_sharpness:
            print(f"{path.name}: scale {scale:.3f}, input sharpness {relative:.2f} of the reference, "
                  "skipped (share shown larger than the shared window)")
            continue
        quality = psnr(receiver, sender)
        verdict = "kept" if quality >= args.min_psnr else "skipped (content differs)"
        print(f"{path.name}: scale {scale:.3f}, {receiver.shape[1]}x{receiver.shape[0]}, "
              f"input sharpness {relative:.2f}, PSNR {quality:.1f} dB, {verdict}")
        if quality < args.min_psnr:
            continue
        split = "val" if index % 8 == 7 else "train"
        cv2.imwrite(str(args.out / split / f"real-{path.stem}-sent.png"), receiver)
        cv2.imwrite(str(args.out / split / f"real-{path.stem}-ref.png"), sender)
        kept += 1
    print(f"kept {kept} of {len(files)} screenshots -> {args.out}")


if __name__ == "__main__":
    main()
