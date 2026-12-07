#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

git -C "$TMP_DIR" init -b main >/dev/null 2>&1
git -C "$TMP_DIR" config user.email test@example.com
git -C "$TMP_DIR" config user.name Test
printf 'hi\n' > "$TMP_DIR/a.txt"
git -C "$TMP_DIR" add a.txt
git -C "$TMP_DIR" commit -m "chore: init" >/dev/null 2>&1

if (cd "$TMP_DIR" && bash "$SCRIPT_DIR/check-git.sh" --check-main-commit >/dev/null 2>&1); then
  printf 'FAIL: must reject direct commit on main\n' >&2
  exit 1
fi

if (cd "$TMP_DIR" && bash "$SCRIPT_DIR/check-git.sh" --branch bad-branch >/dev/null 2>&1); then
  printf 'FAIL: must reject invalid branch prefix\n' >&2
  exit 1
fi

git -C "$TMP_DIR" checkout -b feat/sample-1 >/dev/null 2>&1
(cd "$TMP_DIR" && bash "$SCRIPT_DIR/check-git.sh" --check-main-commit >/dev/null)

printf 'wip\n' >> "$TMP_DIR/a.txt"
git -C "$TMP_DIR" add a.txt
git -C "$TMP_DIR" commit -m "wip: temp" >/dev/null 2>&1
if (cd "$TMP_DIR" && bash "$SCRIPT_DIR/check-git.sh" --check-wip main..HEAD >/dev/null 2>&1); then
  printf 'FAIL: must reject wip: commits in range\n' >&2
  exit 1
fi

printf 'PASS: check-git.sh branch prefix, main-commit and wip guards\n'
