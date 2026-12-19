#!/usr/bin/env bash
set -euo pipefail

root="$(git rev-parse --show-toplevel)"
cd "$root"

hook="$root/.githooks/pre-commit"
if [[ ! -f "$hook" ]]; then
  printf 'ERROR: missing hook script %s\n' "$hook" >&2
  exit 1
fi
if [[ ! -x "$hook" ]]; then
  chmod +x "$hook"
fi
if [[ ! -x "$hook" ]]; then
  printf 'ERROR: hook script is not executable: %s\n' "$hook" >&2
  exit 1
fi

if ! command -v python3 >/dev/null 2>&1; then
  printf 'ERROR: python3 is required for local governance and comment-lint hooks\n' >&2
  exit 1
fi

git config core.hooksPath .githooks

if command -v uv >/dev/null 2>&1 || { [[ -n "${HOME:-}" ]] && [[ -x "$HOME/.local/bin/uv" ]]; }; then
  runtime="uv + python3"
elif python3 -c "import tree_sitter_language_pack" >/dev/null 2>&1; then
  runtime="python3 (tree-sitter-language-pack installed)"
else
  runtime="python3 (run 'pip install -r tools/comment-lint/requirements.txt' for comment-lint)"
fi

printf 'ok: configured core.hooksPath=.githooks (hook executable, runtime: %s)\n' "$runtime"
