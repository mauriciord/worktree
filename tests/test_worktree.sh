#!/usr/bin/env bash
# Dependency-free regression harness. Run with: bash tests/test_worktree.sh
set -eu

SCRIPT_DIR=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT="$SCRIPT_DIR/worktree.sh"
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/worktree-test.XXXXXX")
trap 'rm -rf "$TMP_DIR"' EXIT

PATH="$TMP_DIR/bin:$PATH"
export PATH
mkdir -p "$TMP_DIR/bin"

for editor in code cursor zed; do
    cat > "$TMP_DIR/bin/$editor" <<EOF
#!/usr/bin/env bash
printf '%s %s\n' "$editor" "\$*" >> "$TMP_DIR/launches"
EOF
    chmod +x "$TMP_DIR/bin/$editor"
done

fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
assert_equal() { [[ "$1" == "$2" ]] || fail "$3 (got: $1)"; }
assert_file() { [[ -e "$1" ]] || fail "missing $1"; }

make_repo() {
    local repo=$1
    mkdir -p "$repo"
    git -C "$repo" init -q -b main
    git -C "$repo" config user.email test@example.com
    git -C "$repo" config user.name test
    printf 'test\n' > "$repo/README"
    for dir in .vscode .zed .agents .cursor .claude; do
        mkdir -p "$repo/$dir"
        printf '%s\n' "$dir" > "$repo/$dir/config"
    done
    git -C "$repo" add .
    git -C "$repo" commit -qm initial
}

run_add() {
    local repo=$1
    shift
    (cd "$repo" && bash "$SCRIPT" add "$@" >/dev/null)
}

# Default behavior launches no editor and copies all supported config directories.
repo="$TMP_DIR/default"
make_repo "$repo"
: > "$TMP_DIR/launches"
run_add "$repo" default --skip-node-modules
assert_equal "$(wc -l < "$TMP_DIR/launches" | tr -d ' ')" 0 "default add launched an editor"
for dir in .vscode .zed .agents .cursor .claude; do
    assert_file "$TMP_DIR/default-worktrees/default/$dir/config"
done

# Each explicit editor flag launches exactly its selected CLI once.
for editor in vscode cursor zed; do
    repo="$TMP_DIR/$editor"
    make_repo "$repo"
    : > "$TMP_DIR/launches"
    flag="--$editor"
    run_add "$repo" "$editor" "$flag" --skip-node-modules
    assert_equal "$(wc -l < "$TMP_DIR/launches" | tr -d ' ')" 1 "$flag launch count"
    expected_cli=$editor
    [[ "$editor" == vscode ]] && expected_cli=code
    assert_equal "$(cut -d' ' -f1 < "$TMP_DIR/launches")" "$expected_cli" "$flag selected wrong editor"
done

# Global placement is accepted, and different editor flags are rejected.
repo="$TMP_DIR/global"
make_repo "$repo"
: > "$TMP_DIR/launches"
(cd "$repo" && bash "$SCRIPT" --zed add global --skip-node-modules >/dev/null)
assert_equal "$(cut -d' ' -f1 < "$TMP_DIR/launches")" zed "global editor flag"

repo="$TMP_DIR/conflict"
make_repo "$repo"
if (cd "$repo" && bash "$SCRIPT" --zed add conflict --cursor --skip-node-modules >/dev/null 2>&1); then
    fail "mutually exclusive editor flags succeeded"
fi

printf 'PASS: worktree CLI regression tests\n'
