#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
mode="${1:-run}"
if [[ "$mode" != run && "$mode" != test && "$mode" != service ]]; then
    printf 'Usage: %s [run|test|service]\n' "$0" >&2
    exit 2
fi
python=".venv/bin/python"
if [[ -x ../../.venv/bin/python ]] && ../../.venv/bin/python -c 'import sys; raise SystemExit(sys.version_info[:2] != (3, 12))'; then
    python="../../.venv/bin/python"
fi
if [[ ! -x "$python" ]]; then
    if command -v uv >/dev/null 2>&1; then
        uv venv --python 3.12 --seed .venv
    else
        python3.12 -m venv .venv
    fi
fi
"$python" -c 'import sys; raise SystemExit(sys.version_info[:2] != (3, 12))'
"$python" -m ensurepip --upgrade
requirements="requirements.txt"
[[ "$mode" == test ]] && requirements="requirements-dev.txt"
"$python" -m pip install --disable-pip-version-check -r "$requirements"
if [[ "$mode" == test ]]; then
    "$python" -m ruff check .
    "$python" -m ruff format --check .
    exec "$python" -m pytest
fi
application="src.main:app"
[[ "$mode" == service ]] && application="src.preview:app"
exec "$python" -m uvicorn "$application" --host 127.0.0.1 --port 8000 --no-access-log