#!/bin/bash
# Runs the model tools with the project's Python environment.
#
#   scripts/train.sh setup              create .venv and download open source fonts
#   scripts/train.sh dataset [args...]  generate training pairs (Tools/Dataset)
#   scripts/train.sh train [args...]    train the restoration model (Tools/Model/train.py)
#   scripts/train.sh real-pairs [args...]  make pairs from real share screenshots (Tools/Model/real_pairs.py)
#   scripts/train.sh grow [args...]     grow trained weights into a larger variant (Tools/Model/grow.py)
#   scripts/train.sh export [args...]   export models to Core ML
set -euo pipefail

cd "$(dirname "$0")/.."
command="${1:-}"
shift || true

case "$command" in
    setup)
        # coremltools has wheels up to Python 3.13.
        UV_PYTHON_INSTALL_DIR="$PWD/.python" uv venv --python 3.13 .venv
        uv pip install --python .venv/bin/python -r Tools/Model/requirements.txt
        # Fonts common in screen shares that macOS does not ship (all SIL OFL).
        mkdir -p build/fonts
        curl -fsSL -o build/fonts/jetbrains-mono.zip \
            https://github.com/JetBrains/JetBrainsMono/releases/download/v2.304/JetBrainsMono-2.304.zip
        unzip -o -q -j -d build/fonts build/fonts/jetbrains-mono.zip \
            fonts/ttf/JetBrainsMono-Regular.ttf fonts/ttf/JetBrainsMono-Bold.ttf \
            fonts/ttf/JetBrainsMono-Italic.ttf fonts/ttf/JetBrainsMono-BoldItalic.ttf
        rm build/fonts/jetbrains-mono.zip
        for font in lato/Lato-Regular.ttf lato/Lato-Bold.ttf lato/Lato-Italic.ttf; do
            curl -fsSL -o "build/fonts/$(basename "$font")" "https://github.com/google/fonts/raw/main/ofl/$font"
        done
        curl -fsSL -o build/fonts/Inter.ttf \
            "https://github.com/google/fonts/raw/main/ofl/inter/Inter%5Bopsz%2Cwght%5D.ttf"
        ;;
    dataset)
        mkdir -p build/dataset build/module-cache
        swiftc -O \
            -swift-version 5 \
            -target "$(uname -m)-apple-macos14.0" \
            -module-name SharpenDataset \
            -module-cache-path build/module-cache \
            Tools/Shared/*.swift Tools/Dataset/*.swift \
            -o build/dataset/sharpen-dataset
        exec build/dataset/sharpen-dataset "$@"
        ;;
    train)
        exec .venv/bin/python -u Tools/Model/train.py "$@"
        ;;
    real-pairs)
        exec .venv/bin/python Tools/Model/real_pairs.py "$@"
        ;;
    grow)
        exec .venv/bin/python Tools/Model/grow.py "$@"
        ;;
    export)
        exec .venv/bin/python Tools/Model/export.py "$@"
        ;;
    *)
        sed -n '2,10p' "$0"
        exit 2
        ;;
esac
