#!/usr/bin/env bash
# Compatibility entry point. The verifier requires VERSION, DIGEST and IMAGE.
set -euo pipefail
exec python3 "$(dirname "$0")/release.py"
