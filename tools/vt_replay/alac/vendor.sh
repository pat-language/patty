#!/bin/sh
# The reference with two of its bugs fixed, so that a difference from
# patty.vt is patty's: copies of alacritty_terminal 0.26.0 and vte 0.15.0
# from cargo's registry (fetched first) into vendor/, patched:
# - a row's reset clears every cell (alacritty clears only the cells
#   written since the last reset unless the last cell's background
#   differs, so a widened row keeps an old background);
# - a UTF-8 character completed across two reads consumes its own bytes
#   only (vte consumed every valid byte copied after it when an invalid
#   one followed within 3 bytes, dropping those characters).
set -eu
cd "$(dirname "$0")"
tmp=$(mktemp -d)
printf '[package]\nname = "f"\nversion = "0.1.0"\nedition = "2021"\n[dependencies]\nalacritty_terminal = "=0.26.0"\nvte = "=0.15.0"\n[workspace]\n' > "$tmp/Cargo.toml"
mkdir "$tmp/src" && echo 'fn main() {}' > "$tmp/src/main.rs"
(cd "$tmp" && cargo fetch -q)
rm -rf "$tmp"
reg=$(ls -d "$HOME"/.cargo/registry/src/*/ | head -1)
rm -rf vendor && mkdir vendor
cp -r "$reg/alacritty_terminal-0.26.0" vendor/alacritty_terminal
cp -r "$reg/vte-0.15.0" vendor/vte
chmod -R u+w vendor
python3 - <<'PY'
def patch(p, old, new):
    s = open(p).read()
    assert s.count(old) == 1, (p, old)
    open(p, "w").write(s.replace(old, new))
patch("vendor/alacritty_terminal/src/grid/row.rs",
      "if self.inner[len - 1].discriminant() != template.discriminant() {",
      "if true {")
patch("vendor/vte/src/lib.rs",
      "return valid_bytes - old_bytes;",
      "return c.len_utf8() - old_bytes;")
PY
echo "vendor/ ready"
