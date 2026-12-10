#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$PROJECT_DIR/scripts/environment.sh"
python_bin="$(quota_find_python)"
cli_on_path="$(command -v codex || true)"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/quota-source-install.XXXXXXXX")"
trap 'rm -rf "$scratch"' EXIT

CODEX_QUOTA_BUNDLE_PYTHON=0 "$PROJECT_DIR/build.sh" "$scratch"
quota_build_source_installer "$PROJECT_DIR" "$scratch/quota-source-installer"
"$scratch/quota-source-installer" "$scratch/Codex Quota Overlay.app" "$python_bin" "$cli_on_path" "$@"
