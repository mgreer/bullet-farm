#!/bin/bash
# Starts the dashboard (scripts/factory-dashboard.py) with uv, which installs Python 3.12 or newer and the websockets library on
# first use. Every argument goes to the dashboard. See docs/factory/dashboard.md.
if ! command -v uv >/dev/null 2>&1; then
  echo "factory-dashboard: uv is not installed, and the dashboard needs it (it installs Python and the websockets library)." >&2
  echo "Install it with: brew install uv   (or see https://docs.astral.sh/uv/getting-started/installation/)" >&2
  exit 127
fi
exec uv run --script "$(cd "$(dirname "$0")" && pwd)/factory-dashboard.py" "$@"
