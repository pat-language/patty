#!/bin/sh
# Run scripts through patty.vt and alacritty_terminal (tools/vt_replay/alac,
# a Rust program: cargo) and report the ones whose outputs differ.
#
#     tools/vt_replay/diff.sh CASE...
set -eu
here=$(cd "$(dirname "$0")" && pwd)
(cd "$here" && pat build --release 2>&1 | grep -E "error" && exit 1 || true)
(cd "$here/alac" && cargo build --release -q)
fail=0
for f in "$@"; do
  "$here/alac/target/release/alac" "$f" > "$f.alac" 2>&1 || echo "EXIT $?" >> "$f.alac"
  "$here/target/release/vt_replay" "$f" > "$f.pat" 2>&1 || echo "EXIT $?" >> "$f.pat"
  if ! cmp -s "$f.alac" "$f.pat"; then
    fail=$((fail + 1))
    echo "DIFF $f"
  fi
done
echo "$# scripts, $fail differ"
