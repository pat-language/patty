"""Replay a script of terminal operations on patty.vt and print the
state at its checkpoints, as tools/vt_replay/alac prints alacritty's: the
two outputs are compared line for line (tools/vt_diff.sh).

Operations, one a line: `N cols rows history` a new terminal, `F hex`
bytes fed, `Y` a held synchronized update applied, `R cols rows` a
resize, `S delta bottom` a scroll of the view, `L action col row` a
selection, `C` a checkpoint (the render, cursor, modes, reports, title,
clipboard, selection), `H` the history as text.
"""

from std.fs import read_file
from std.process import argv
from patty.vt import Vt, new_vt

def __esc(s: str) -> str:
    """Control characters made visible.

    s: the text.
    returns: it, `\\xNN` for each control character, `\\\\` for `\\`.
    """
    var parts: list[str] = []
    for ch in s:
        var c = int(ch)
        if c < 32 or c == 127:
            parts.append(f"\\x{c:02x}")
        elif ch == '\\':
            parts.append("\\\\")
        else:
            parts.append(str(ch))
    return "".join(parts)

def __unhex(h: str) -> list[uint8]:
    """Bytes from their hexadecimal text (lowercase).

    h: the text.
    returns: the bytes.
    """
    var n = h.byte_len() / 2
    var out: list[uint8] = []
    out.reserve(n)
    for i in range(n):
        var hi = int(h.byte(2 * i))
        var lo = int(h.byte(2 * i + 1))
        hi = hi - 87 if hi >= 97 else hi - 48
        lo = lo - 87 if lo >= 97 else lo - 48
        out.append(uint8(hi * 16 + lo))
    return out

def main() -> int:
    """Run the script named on the command line.

    returns: 0, or 1 when it cannot be read.
    """
    var args = argv()
    var text = ""
    match read_file(args[0]):
        case Ok(t):
            text = t
        case Err(e):
            eprint(e.message())
            return 1
    var v = new_vt(10, 4, 100)
    var out: list[str] = []
    for line in text.split("\n"):
        if line == "":
            continue
        var w = line.split(" ")
        var op = w[0]
        if op == "N":
            v = new_vt(int(w[1]), int(w[2]), int(w[3]))
            out.append("# " + line + "\n")
        elif op == "F":
            v.feed(__unhex(w[1] if len(w) > 1 else ""))
        elif op == "Y":
            v.flush_sync()
        elif op == "R":
            v.resize(int(w[1]), int(w[2]))
        elif op == "S":
            v.scroll(int(w[1]), int(w[2]) != 0)
        elif op == "L":
            v.select(int(w[1]), int(w[2]), int(w[3]))
        elif op == "C":
            out.append("render\n" + __esc(v.render()) + "\n")
            out.append(
                f"cursor {v.cursor()} mode {v.mode} offset {v.screens[0].offset} hist {v.history_size()}\n",
            )
            out.append("replies " + __esc(v.take_replies()) + "\n")
            out.append("title " + __esc(v.title) + "\n")
            out.append("clip " + __esc(v.take_clipboard()) + "\n")
            out.append("selection " + __esc(v.selection()) + "\n")
        elif op == "H":
            out.append("history " + __esc(v.history()) + "\n")
    var all = "".join(out)
    if all.ends_with("\n"):
        all = all[0:len(all) - 1]
    print(all)
    return 0
