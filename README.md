# Sharpen

A macOS app that makes blurry screen shares (Zoom, Slack huddles, Teams, …)
easier to read on the receiving end, with a focus on code and text.

Sharpen captures the meeting window with ScreenCaptureKit, runs each new frame
through a GPU image pipeline (or a small neural network) and shows the result
in a click-through overlay exactly on top of the meeting window, like a
filter.

## Requirements

- macOS 14 or later
- Xcode or the Command Line Tools (`xcode-select --install`)

## Build and run

```sh
scripts/build.sh          # release build -> build/Sharpen.app
open build/Sharpen.app
```

`scripts/build.sh debug` builds without optimizations and with debug info.

The app's window is just a toolbar. Click **Choose Window…** and pick the
window that shows the screen share. The enhanced image is then shown in a
borderless, click-through window placed exactly on top of the captured
window. It follows the window when it moves, is resized or changes stacking
order, and is not part of the capture itself. **Stop** removes it again.

**Compare** shows the original on the left and the sharpened image on the
right of a divider, which has a handle on the overlay to drag it;
**Original** shows the unprocessed capture. The slider button opens the tuning settings, including
the switch between the AI restoration model and the filter.

The app is ad-hoc signed, so macOS may ask for screen recording permission
again after a rebuild.

To diagnose capture or overlay problems, start the binary with debug logging:

```sh
SHARPEN_DEBUG=1 build/Sharpen.app/Contents/MacOS/Sharpen
```

It logs captured frames, draws and the overlay position, and colors empty
areas: blue where a view draws without a frame, orange or pink where the
overlay does not draw at all.

## How it works

Meeting apps send screen shares downscaled, with 4:2:0 chroma subsampling and
at a low bitrate. Text ends up with soft edges, color fringes around colored
text, and ringing/block noise. The pipeline (`Sources/Core/Enhancer.swift`)
undoes as much of that as possible without inventing detail:

1. **Clean up and color edges:** a guided filter with luma as the guide.
   Per window, color is fitted as a linear function of luma, which realigns
   blurred color edges with the sharper luma edges, and luma is smoothed
   edge-preservingly to remove compression noise.
2. **Scaling** to the view size with Lanczos.
3. **Crisp edges:** transitions are steepened within the local luma min/max,
   plus optional unsharp masking clamped to the same range (no halos).

How far the crisp stage looks for both sides of an edge (the edge width)
matters: too small leaves edges soft, too large fills in the gaps in small
text. By default it is set automatically: `EdgeWidthEstimator` measures how
wide the blurred edges in the captured frames are (contrast divided by the
steepest gradient, averaged over high-contrast edges), about once a second,
and the crisp stage uses 0.6 times that. The factor is deliberately
conservative because a frame often mixes larger code with smaller terminal
text.

The kernels are Metal source compiled at runtime by Core Image, so no `metal`
compiler (full Xcode) is needed to build.

## Evaluation

```sh
scripts/eval.sh                   # score the defaults, write comparison images
scripts/eval.sh --sweep           # grid search over the parameters
scripts/eval.sh --set denoise=0.8 --set radius=4
scripts/eval.sh --calibrate       # measured edge width vs. fixed edge widths
scripts/eval.sh --codec-sweep     # bits sent and quality lost per H.264 setting
```

`--set edgeWidth=3` uses a fixed edge width, `--set edgeWidth=auto` (the
default) the measured one.

The evaluation tool (`Tools/Eval`) renders crisp reference screens (syntax
highlighted code in dark and light themes, and prose), degrades them like a
meeting app does (downscale, H.264 round trip through VideoToolbox with 4:2:0
chroma, upscale back to window size), enhances them and compares with the
reference:

- **PSNR** (luma) – pixel error, higher is better
- **GMSD** (luma) – gradient similarity deviation, sensitive to soft or
  misplaced edges, lower is better
- **chroma PSNR** – color error, higher is better
- **CER** – character error rate of Apple Vision OCR against the source text,
  a proxy for readability, lower is better

Comparison images (reference | degraded | enhanced) and magnified crops are
written to `build/eval/`. The tool needs GPU access.

### Real screenshots

```sh
scripts/eval.sh --image testdata/share.png --crop 790,420,900,280
```

Enhances a real screenshot of a screen share and writes original | enhanced
crops (`--crop x,y,width,height` in image pixels, top left origin; repeatable)
plus the full enhanced image. Without a reference there are no quality
metrics; the tool prints how much text Apple Vision finds and how confident it
is, which is only a rough proxy. `--scale` simulates viewing the share larger
or smaller. `testdata/` is ignored by git, since screenshots of colleagues'
screens usually contain things that should not be published.

## Restoration model (work in progress)

`Tools/Model` holds a small residual CNN for restoring screen share frames,
trained in PyTorch and run with Core ML. It needs `uv`
(`brew install uv`); `scripts/train.sh setup` creates `.venv` with Python 3.13,
since coremltools has no wheels for newer versions, and downloads a few open
source fonts common in shares (JetBrains Mono, Lato, Inter) to `build/fonts`.

```sh
scripts/train.sh setup
scripts/train.sh dataset --count 4000                    # -> build/dataset/train
scripts/train.sh dataset --out build/dataset/val --seed 2 --count 200
scripts/train.sh train --variant medium                  # -> build/models/medium-best.pt
scripts/train.sh export                                  # all size variants -> build/models/
scripts/eval.sh --benchmark-model build/models/medium.mlpackage
```

The training data (`Tools/Dataset`) is synthetic: random IDE, chat, document
and terminal screens with generated code, prose (English and Swedish), logs,
tables and UI elements, in varied fonts, sizes and color themes. Each screen
is rendered at the sender's resolution, scaled down to a random sent size,
passed through H.264 at a random quality, and paired with a crisp rendering
at the receiver's window size. `--render-only` writes just the screens, to
check the generator.

The benchmark measures the time per frame on the Neural Engine and the GPU.
On an M4 Pro at 1760×1176, an untrained model takes:

| variant | parameters | Neural Engine | GPU   |
|---------|-----------:|--------------:|------:|
| tiny    |     12,764 |        6.7 ms | 3.8 ms |
| small   |     62,444 |        7.9 ms | 11 ms |
| medium  |    176,700 |         14 ms | 35 ms |
| large   |    383,180 |         26 ms | 57 ms |
