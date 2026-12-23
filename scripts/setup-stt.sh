#!/bin/bash
# One-click Local Whisper Apple Silicon setup for Blueski v2.7.0 (mlx-whisper, ~144 MB base.en model)
set -eu
STT_DIR="$HOME/Library/Application Support/Blueski/stt"
VENV="$STT_DIR/whisper-venv"
mkdir -p "$STT_DIR"
chmod 700 "$STT_DIR"

UV_BIN="$(command -v uv 2>/dev/null || echo "$HOME/.local/bin/uv")"
if [ ! -x "$UV_BIN" ]; then
    echo "Error: uv is required for Local Whisper setup." >&2
    echo "Install it via Homebrew (brew install uv) or https://docs.astral.sh/uv/getting-started/installation/ and re-run." >&2
    exit 1
fi

PY_BIN=""
for p in /usr/local/bin/python3.13 /opt/homebrew/bin/python3.13 /usr/local/bin/python3.12 /opt/homebrew/bin/python3.12; do
    if [ -x "$p" ]; then PY_BIN="$p"; break; fi
done

if [ ! -x "$VENV/bin/python" ]; then
    if [ -n "$PY_BIN" ]; then
        "$UV_BIN" venv --python "$PY_BIN" "$VENV"
    else
        "$UV_BIN" venv --python 3.13 "$VENV"
    fi
fi

"$UV_BIN" pip install --python "$VENV/bin/python" mlx-whisper
"$VENV/bin/python" -c "import mlx, mlx_whisper; print('Blueski Local Whisper ready')"
