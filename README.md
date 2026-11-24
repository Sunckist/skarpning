# Skärpning!

A macOS app that makes blurry screen shares (Zoom, Slack huddles, Teams, …)
easier to read on the receiving end, with a focus on code and text.

Skärpning! (the project is called sharpen) captures the meeting window with
ScreenCaptureKit, restores each new frame with a small neural network on the
Neural Engine and shows the result in a click-through overlay exactly on top
of the meeting window, like a filter.

## Installation

Requires a Mac with Apple silicon (M1 or later) and macOS 14 or later.

1. Download `Skärpning.dmg` from the
   [releases](https://github.com/Sunckist/sharpen/releases), open it and
   drag Skärpning! to Applications.
2. Start Skärpning! from Applications. The app is not signed with an Apple
   Developer ID, so macOS blocks the first start: click Done, open
   System Settings > Privacy & Security, click Open Anyway next to the
   message about Skärpning! and confirm. This is needed only once.
3. Click the window that shows the screen share. macOS asks for permission
   to record the screen: allow Skärpning! under System Settings > Privacy &
   Security > Screen & System Audio Recording, and start it again if macOS
   asks to.

The sharpened image is then shown on top of the window. The panel at the
top of the window switches between sharpened and original, and × quits.
To update, replace the app in Applications with the one from a newer
release.

## Requirements for building

- macOS 14 or later
- Xcode or the Command Line Tools (`xcode-select --install`)

## Build and run

```sh
scripts/build.sh          # release build -> build/Skärpning.app
open build/Skärpning.app
```

`scripts/build.sh debug` builds without optimizations and with debug info.
`scripts/package.sh` builds the distribution version (with the default
model from `Models/` and no development paths) and packages it as
`build/Skärpning.dmg`, with "Skärpning!.app" and a link to Applications.
Without an Apple Developer ID, Gatekeeper blocks the first start on other
Macs: open the app with right click > Open, or allow it under System
Settings > Privacy & Security.
`scripts/release.sh 0.2.0` publishes a release: it sets the version,
packages the disk image, commits the version, pushes main and creates the
GitHub release `v0.2.0` with the image attached. The release notes are the
commits since the previous release, unless given as a second argument. It
needs the GitHub CLI (`gh`) signed in and asks before publishing.
The build bundles `build/models/Restoration.mlpackage` if it exists, else
the default model from `Models/` (see [Models](#models)). A development build prefers the file
in `build/models` itself and reloads it when it changes, so a newly
exported model is picked up without a rebuild or restart.

The app has no window of its own. It starts with a window picker like
macOS's own: click the window that shows the screen share, or press Escape
to quit. The sharpened image
is then shown in a borderless, click-through window placed exactly on top
of the captured window, which follows the window when it moves, is resized
or changes stacking order, and is not part of the capture itself. While the
window is moved, or the mouse drags in it (e.g. to pan a zoomed-in share),
the overlay steps aside and shows again once the model has restored the new
view. A small
panel docked at the top of the window has a switch between sharpened and
original, ⓘ for the version and build number, and × to quit.
Cancelling the picker or closing the window also quits.

The app captures the screen area the chosen window covers (without its own
windows) rather than the window alone: some apps draw the shared screen in a
separate layer on top of their window, e.g. Slack huddles, which a window
capture gets as black. This needs the screen recording permission.

Started with `--developer` (`open build/Skärpning.app --args --developer`)
the panel offers **Original**, **Compare** and **Skärpning!** instead:
**Compare** shows the original on the left and the sharpened image on the
right of a divider, which can be dragged on the overlay.

macOS ties the screen recording permission to the app's signature. Run
`scripts/make-signing-identity.sh` once to create a self-signed "Sharpen
Development" certificate in the login keychain; `scripts/build.sh` signs with
it, so the permission survives rebuilds. Without it the app is signed ad hoc
and macOS asks again after every build.

To diagnose capture, model or overlay problems, start the binary with debug
logging:

```sh
SHARPEN_DEBUG=1 build/Skärpning.app/Contents/MacOS/Sharpen
```

It logs captured frames, restoration times, draws and the overlay position,
and colors empty areas: blue where the overlay draws without a frame, orange
or pink where it does not draw at all.

## How it works

Meeting apps send screen shares downscaled, with 4:2:0 chroma subsampling and
at a low bitrate. Text ends up with soft edges, color fringes around colored
text and block noise.

The restoration model (`Tools/Model`) is a residual CNN that runs at half
resolution (pixel unshuffle) and predicts a correction to the frame. It is
trained on synthetic screens degraded the way a share is (see below), so it
learns what blurred, compressed glyphs and UI look like and how to undo that,
without being able to invent text that is not in the frame.

`ModelRestorer` runs it with Core ML on frames of any size, in overlapping
512×512 tiles: the frame is rendered once into a padded buffer, tiles are
copied out of it, and only the inner part of each tile is kept, so seams do
not show. A tile whose input is identical to the previous frame's keeps its
previous output, so a mostly static share only runs the model where something
changed. Frames that arrive while the model is busy replace the pending one,
so it never falls behind; until a frame is restored, the original is shown.

## Restoration model

Training needs `uv` (`brew install uv`). `scripts/train.sh setup` creates
`.venv` with Python 3.13, since coremltools has no wheels for newer versions,
and downloads a few open source fonts common in shares (JetBrains Mono, Lato,
Inter) to `build/fonts`.

```sh
scripts/train.sh setup
scripts/train.sh dataset --count 6000                    # -> build/dataset/train
scripts/train.sh dataset --out build/dataset/val --seed 2 --count 200
scripts/train.sh train --variant medium                  # -> build/models/medium-best.pt
scripts/train.sh export --variant medium --weights build/models/medium-best.pt \
    --size 512x512 --name Restoration                    # -> build/models/Restoration.mlpackage
scripts/build.sh
```

The training data (`Tools/Dataset`) is synthetic: random IDE, chat, document
and terminal screens with generated code, prose (English and Swedish),
amounts, typographic symbols, logs, tables and UI elements, in varied fonts,
sizes and color themes. Each screen is rendered at the sender's resolution,
scaled down to a random sent size, passed through H.264 at a random quality,
and paired with a crisp rendering at the receiver's window size.
`--render-only` writes just the screens, to check the generator.

Real pairs complement the synthetic data. With the shared window and the
receiving meeting window side by side on one screen, take screenshots
(e.g. `screencapture -x -D 1 testdata/pairs/$(date +%H%M%S).png` every few
seconds while clicking around), then:

```sh
scripts/train.sh real-pairs              # -> build/dataset/real/{train,val}
scripts/train.sh real-pairs --mix        # synthetic + real -> build/dataset/mixed
scripts/train.sh train --variant medium --init build/models/medium-best.pt \
    --name medium-real --data build/dataset/mixed --steps 8000 --lr 3e-4
scripts/eval.sh --pairs build/dataset/real/val   # score the model on real shares
```

`real-pairs` matches the two views with SIFT, crops matching areas and skips
screenshots where the receiver lagged behind, or where the meeting app shows
the share larger than the shared window (there is no crisp original at that
size). About one in eight pairs is kept for validation only.

The loss is squared error in luma, chroma (weighted lower) and luma
gradients. An L1 loss barely moves away from the input: for blurred text on
a mostly flat background the median target is close to the blurred input.

The model comes in four sizes. On an M4 Pro, one 1760×1176 frame takes:

| variant | parameters | Neural Engine | GPU   |
|---------|-----------:|--------------:|------:|
| tiny    |     12,764 |        6.7 ms | 3.8 ms |
| small   |     62,444 |        7.9 ms | 11 ms |
| medium  |    176,700 |         14 ms | 35 ms |
| large   |    383,180 |         26 ms | 57 ms |

## Models

`Models/` holds the trained models, as Core ML packages for the app and as
PyTorch weights (`.pt`) to fine-tune or grow further (`--init`,
`scripts/train.sh grow`). On 17 held-out pairs from real Slack shares
(PSNR 26.0 dB as received):

| model | parameters | training | PSNR | full 3510×2140 frame |
|-------|-----------:|----------|-----:|---------------------:|
| `large-real` (default) | 383,180 | grown from medium, 30,000 steps on synthetic + real pairs; 8-bit | 31.0 dB | 74 ms |
| `medium-real` | 176,700 | `medium-synthetic` + 30,000 steps on synthetic + real pairs | 30.1 dB | 62 ms |
| `medium-synthetic` | 176,700 | 60,000 steps on synthetic screens | 28.3 dB | 62 ms |

`large-real` is exported with 8-bit weights and activations
(`scripts/train.sh export --quantize w8a8`, calibrated on real pairs), which
the Neural Engine computes 1.6 times faster than 16-bit floats for 0.06 dB
less. Weights only in 8 bits (`--quantize w8`) are smaller but not faster.

The real pairs are screenshots of internal screens, but the models cannot
give them back: they are a thousandth of the size of those images and
only see about 40×40 pixels at a time, so they learn what blurred edges
and glyph parts should look like, not words or images.

## Evaluation

```sh
scripts/eval.sh                   # score the model, write comparison images
scripts/eval.sh --model build/models/other.mlpackage
scripts/eval.sh --codec-sweep     # bits sent and quality lost per H.264 setting
scripts/eval.sh --benchmark-model build/models/medium.mlpackage
scripts/eval.sh --image testdata/share.png --benchmark-restore
```

The evaluation tool (`Tools/Eval`) renders crisp reference screens (syntax
highlighted code in dark and light themes, and prose), degrades them like a
meeting app does (downscale, H.264 round trip through VideoToolbox with 4:2:0
chroma, upscale back to window size), restores them and compares with the
reference:

- **PSNR** (luma) – pixel error, higher is better
- **GMSD** (luma) – gradient similarity deviation, sensitive to soft or
  misplaced edges, lower is better
- **chroma PSNR** – color error, higher is better
- **CER** – character error rate of Apple Vision OCR against the source text,
  a proxy for readability, lower is better

Comparison images (reference | degraded | restored) and magnified crops are
written to `build/eval/`. The tool needs GPU and Neural Engine access.

`--benchmark-model` times a model on each kind of compute unit;
`--benchmark-restore` times each step of restoring whole screenshots, with
all tiles changed and with none.

### Real screenshots

```sh
scripts/eval.sh --image testdata/share.png --crop 790,420,900,280
```

Restores a real screenshot of a screen share and writes original | restored
crops (`--crop x,y,width,height` in image pixels, top left origin; repeatable)
plus the full restored image. Without a reference there are no quality
metrics; the tool prints how much text Apple Vision finds and how confident it
is, which is only a rough proxy. `--scale` simulates viewing the share larger
or smaller. `testdata/` is ignored by git, since screenshots of real screen shares
may contain things that should not be published.
