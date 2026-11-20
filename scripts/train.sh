#!/bin/bash
# Runs the model tools in Tools/Model with the project's Python environment.
#
#   scripts/train.sh setup              create .venv with the dependencies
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
        ;;
    export)
        exec .venv/bin/python Tools/Model/export.py "$@"
        ;;
    *)
        sed -n '2,6p' "$0"
        exit 2
        ;;
esac
