#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$PROJECT_DIR/scripts/environment.sh"
mode="${1:---build}"
[[ "$mode" == --build || "$mode" == --install || "$mode" == --test || "$mode" == --developer-id ]] || {
  printf 'Usage: ./check-environment.sh [--build|--install|--test|--developer-id]\n' >&2; exit 2;
}
[[ "$(uname -s)" == Darwin ]] || { printf 'This app requires macOS.\n' >&2; exit 1; }
/usr/bin/xcrun --find swiftc >/dev/null || { printf 'Install Xcode Command Line Tools with xcode-select --install.\n' >&2; exit 1; }
python_bin="$(quota_find_python)"
if [[ "$mode" == --developer-id ]]; then
  exec "$python_bin" -B "$PROJECT_DIR/packaging/developer_id.py" check
fi
openssl_bin="$(quota_find_openssl)"
printf 'Build dependencies ready: %s; %s\n' "$("$python_bin" --version)" "$("$openssl_bin" version)"
if [[ "$mode" == --install ]]; then
  scratch="$(mktemp -d "${TMPDIR:-/tmp}/quota-source-check.XXXXXXXX")"
  trap 'rm -rf "$scratch"' EXIT
  quota_build_source_installer "$PROJECT_DIR" "$scratch/check-cli"
  "$scratch/check-cli" --check-cli "$python_bin" "$(command -v codex || true)" "${@:2}"
fi
