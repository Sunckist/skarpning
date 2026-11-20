# Sharpen

A macOS app that makes blurry screen shares (Zoom, Slack huddles, Teams, …)
easier to read on the receiving end, with a focus on code and text.

Sharpen captures the meeting window with ScreenCaptureKit, runs each new frame
through a GPU image pipeline and shows the result in its own window.

## Requirements

- macOS 14 or later
- Xcode or the Command Line Tools (`xcode-select --install`)

## Build and run

```sh
scripts/build.sh          # release build -> build/Sharpen.app
open build/Sharpen.app
```

`scripts/build.sh debug` builds without optimizations and with debug info.
