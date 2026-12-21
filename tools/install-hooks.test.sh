#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

REPO="$TMP_DIR/repo"
mkdir -p "$REPO/.githooks" "$REPO/tools/comment-lint" "$TMP_DIR/home" "$TMP_DIR/bin" "$TMP_DIR/missing-pkg" "$TMP_DIR/stub-pkg"

cp "$REPO_ROOT/.githooks/pre-commit" "$REPO/.githooks/pre-commit"
cp "$REPO_ROOT/tools/install-hooks.sh" "$REPO/tools/install-hooks.sh"
cp "$REPO_ROOT/tools/check-git.sh" "$REPO/tools/check-git.sh"
cp "$REPO_ROOT/tools/check-governance.py" "$REPO/tools/check-governance.py"
cp "$REPO_ROOT/tools/comment-lint/pre-commit" "$REPO/tools/comment-lint/pre-commit"
cp "$REPO_ROOT/tools/comment-lint/check.py" "$REPO/tools/comment-lint/check.py"
cp "$REPO_ROOT/tools/comment-lint/languages.json" "$REPO/tools/comment-lint/languages.json"
cp "$REPO_ROOT/tools/comment-lint/requirements.txt" "$REPO/tools/comment-lint/requirements.txt"
chmod +x "$REPO/tools/install-hooks.sh" "$REPO/tools/check-git.sh" "$REPO/tools/comment-lint/pre-commit"

for cmd in git bash sh chmod grep cat rm mkdir cp; do
  cmd_path="$(command -v "$cmd")"
  ln -s "$cmd_path" "$TMP_DIR/bin/$cmd"
done
ln -s "$(python3 -c 'import sys; print(sys.executable)')" "$TMP_DIR/bin/python3"
NO_UV_PATH="$TMP_DIR/bin"

cat > "$TMP_DIR/missing-pkg/tree_sitter_language_pack.py" <<'EOF'
raise ModuleNotFoundError("No module named 'tree_sitter_language_pack'")
EOF

cat > "$TMP_DIR/stub-pkg/tree_sitter_language_pack.py" <<'EOF'
class Point:
    def __init__(self, row):
        self.row = row


class Node:
    def __init__(self, kind, row, start_byte, end_byte, children=()):
        self.type = kind
        self.start_point = Point(row)
        self.start_byte = start_byte
        self.end_byte = end_byte
        self.named_children = list(children)


class Tree:
    def __init__(self, root):
        self.root_node = root


class Parser:
    def parse(self, source):
        children = []
        offset = 0
        for row, line in enumerate(source.splitlines(True)):
            stripped = line.lstrip(b" \t")
            if stripped.startswith(b"#"):
                start = offset + (len(line) - len(stripped))
                end = offset + len(line.rstrip(b"\r\n"))
                children.append(Node("comment", row, start, end))
            offset += len(line)
        return Tree(Node("module", 0, 0, len(source), children))


def get_parser(language):
    return Parser()
EOF

git -C "$REPO" init -b main >/dev/null 2>&1
git -C "$REPO" config user.email test@example.com
git -C "$REPO" config user.name Test
printf 'seed\n' > "$REPO/seed.txt"
git -C "$REPO" add seed.txt
git -C "$REPO" commit -m "chore: seed" >/dev/null 2>&1

chmod -x "$REPO/.githooks/pre-commit"
(cd "$REPO" && PATH="$NO_UV_PATH" HOME="$TMP_DIR/home" bash tools/install-hooks.sh >/dev/null)

hooks_path="$(git -C "$REPO" config --get core.hooksPath)"
if [[ "$hooks_path" != ".githooks" ]]; then
  printf 'FAIL: expected core.hooksPath=.githooks, got %s\n' "$hooks_path" >&2
  exit 1
fi
if [[ ! -x "$REPO/.githooks/pre-commit" ]]; then
  printf 'FAIL: .githooks/pre-commit must be executable\n' >&2
  exit 1
fi

set +e
missing_out="$(cd "$REPO" && PATH="$NO_UV_PATH" HOME="$TMP_DIR/home" PYTHONPATH="$TMP_DIR/missing-pkg" "$REPO/tools/comment-lint/pre-commit" 2>&1)"
missing_rc=$?
set -e
if [[ "$missing_rc" -eq 0 || "$missing_rc" -eq 127 ]]; then
  printf 'FAIL: expected non-zero non-127 exit without uv/package, got %d\n' "$missing_rc" >&2
  exit 1
fi
if ! printf '%s' "$missing_out" | grep -q 'pip install -r tools/comment-lint/requirements.txt'; then
  printf 'FAIL: missing pip install hint in output: %s\n' "$missing_out" >&2
  exit 1
fi

printf 'clean\n' > "$REPO/note.txt"
git -C "$REPO" add note.txt
(cd "$REPO" && PATH="$NO_UV_PATH" HOME="$TMP_DIR/home" PYTHONPATH="$TMP_DIR/stub-pkg" git commit -m "chore: clean" >/dev/null 2>&1)

printf 'trailing   \n' > "$REPO/note.txt"
git -C "$REPO" add note.txt
if (cd "$REPO" && PATH="$NO_UV_PATH" HOME="$TMP_DIR/home" PYTHONPATH="$TMP_DIR/stub-pkg" git commit -m "chore: ws" >/dev/null 2>&1); then
  printf 'FAIL: hook must block staged trailing whitespace\n' >&2
  exit 1
fi
git -C "$REPO" checkout -- note.txt
git -C "$REPO" reset -q HEAD -- note.txt

printf 'x = 1\n%s forbidden\n' '#' > "$REPO/bad.py"
git -C "$REPO" add bad.py
if (cd "$REPO" && PATH="$NO_UV_PATH" HOME="$TMP_DIR/home" PYTHONPATH="$TMP_DIR/stub-pkg" git commit -m "chore: py comment" >/dev/null 2>&1); then
  printf 'FAIL: hook must block forbidden Python comment\n' >&2
  exit 1
fi
git -C "$REPO" reset -q HEAD -- bad.py
rm -f "$REPO/bad.py"

printf '%s!/bin/sh\n%s forbidden\necho ok\n' '#' '#' > "$REPO/bad.sh"
git -C "$REPO" add bad.sh
if (cd "$REPO" && PATH="$NO_UV_PATH" HOME="$TMP_DIR/home" PYTHONPATH="$TMP_DIR/stub-pkg" git commit -m "chore: sh comment" >/dev/null 2>&1); then
  printf 'FAIL: hook must block forbidden shell comment\n' >&2
  exit 1
fi
git -C "$REPO" reset -q HEAD -- bad.sh
rm -f "$REPO/bad.sh"

printf 'agents\n' > "$REPO/AGENTS.md"
git -C "$REPO" add AGENTS.md
if (cd "$REPO" && PATH="$NO_UV_PATH" HOME="$TMP_DIR/home" PYTHONPATH="$TMP_DIR/stub-pkg" git commit -m "chore: gov fail" >/dev/null 2>&1); then
  printf 'FAIL: hook must block governance error\n' >&2
  exit 1
fi
git -C "$REPO" reset -q HEAD -- AGENTS.md
rm -f "$REPO/AGENTS.md"

git -C "$REPO" checkout -b bad-branch >/dev/null 2>&1
printf 'ok\n' > "$REPO/ok.txt"
git -C "$REPO" add ok.txt
if (cd "$REPO" && PATH="$NO_UV_PATH" HOME="$TMP_DIR/home" PYTHONPATH="$TMP_DIR/stub-pkg" git commit -m "chore: bad branch" >/dev/null 2>&1); then
  printf 'FAIL: hook must block invalid branch name\n' >&2
  exit 1
fi
git -C "$REPO" reset -q HEAD -- ok.txt
rm -f "$REPO/ok.txt"
git -C "$REPO" checkout main >/dev/null 2>&1
git -C "$REPO" branch -D bad-branch >/dev/null 2>&1

WT="$TMP_DIR/wt"
git -C "$REPO" worktree add -b feat/wt-test "$WT" main >/dev/null 2>&1
printf 'wt\n' > "$WT/wt.txt"
git -C "$WT" add wt.txt
(cd "$WT" && PATH="$NO_UV_PATH" HOME="$TMP_DIR/home" PYTHONPATH="$TMP_DIR/stub-pkg" git commit -m "feat: worktree commit" >/dev/null 2>&1)

printf 'PASS: install-hooks.sh, .githooks/pre-commit, and comment-lint python3 fallback\n'
