#!/bin/bash
# Shared dependency resolution; no writes or authentication requests.
quota_find_python() {
  local candidate="${CODEX_QUOTA_PYTHON:-/usr/bin/python3}"
  [[ "$candidate" == /* && -x "$candidate" ]] || { printf 'Python executable not found. Set CODEX_QUOTA_PYTHON to an absolute path.\n' >&2; return 1; }
  "$candidate" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' || {
    printf 'Python 3.9 or newer is required.\n' >&2; return 1;
  }
  printf '%s\n' "$candidate"
}

quota_find_openssl() {
  local candidate detected
  if [[ -n "${CODEX_QUOTA_OPENSSL:-}" ]]; then
    candidate="$CODEX_QUOTA_OPENSSL"
    [[ "$candidate" == /* && -x "$candidate" && "$("$candidate" version 2>/dev/null)" == 'OpenSSL 3.'* ]] || {
      printf 'CODEX_QUOTA_OPENSSL must point to OpenSSL 3 (system LibreSSL is unsupported).\n' >&2; return 1;
    }
    printf '%s\n' "$candidate"; return
  fi
  detected="$(command -v openssl || true)"
  for candidate in "$detected" /opt/homebrew/opt/openssl@3/bin/openssl /usr/local/opt/openssl@3/bin/openssl; do
    if [[ -n "$candidate" && -x "$candidate" && "$("$candidate" version 2>/dev/null)" == 'OpenSSL 3.'* ]]; then
      printf '%s\n' "$candidate"; return
    fi
  done
  printf 'OpenSSL 3 is required before signing. Install it (for example: brew install openssl@3), or set CODEX_QUOTA_OPENSSL. No signing identity was created.\n' >&2
  return 1
}

quota_find_codex() {
  local candidate detected
  if [[ -n "${CODEX_QUOTA_CODEX:-}" ]]; then
    [[ "$CODEX_QUOTA_CODEX" == /* && -x "$CODEX_QUOTA_CODEX" ]] || {
      printf 'CODEX_QUOTA_CODEX must be an executable absolute path.\n' >&2; return 1;
    }
    printf '%s\n' "$CODEX_QUOTA_CODEX"; return
  fi
  detected="$(command -v codex || true)"
  for candidate in "$HOME/.local/bin/codex" /opt/homebrew/bin/codex /usr/local/bin/codex "$detected"; do
    if [[ -n "$candidate" && -x "$candidate" ]]; then printf '%s\n' "$candidate"; return; fi
  done
  printf 'Codex CLI not found. Install/login to Codex separately or set CODEX_QUOTA_CODEX.\n' >&2
  return 1
}
