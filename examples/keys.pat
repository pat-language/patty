"""Every event the terminal sends, decoded, as a scrolling log: keys with
their modifiers and whether they came by the kitty keyboard protocol or
as legacy sequences, mouse events with their button, place and
modifiers, pastes, focus changes, resizes, each with the bytes it came
as. To see which combinations survive a chain of terminals (Ghostty,
mosh, tmux).

Ctrl-C, Tab and Escape are logged like any key: Ctrl-Q (or F10) quits.
With a path argument, the log is also written to that file.

    cd examples && pat run keys.pat [log.txt]
"""

from patty.term import open_terminal, TermError
from patty.style import Style, BOLD, GRAY, CYAN, YELLOW, GREEN, MAGENTA
from patty.input import Event
from std.args import argv
from std.fs import open

def __color(e: Event) -> int:
    """A log line's color, by the event's kind and origin.

    e: the event.
    returns: the color.
    """
    if e.kind == "key":
        return GREEN if e.via == "kitty" else CYAN
    if e.kind == "mouse":
        return YELLOW
    return MAGENTA

def main() throws TermError:
    """Log events until Ctrl-Q.

    throws TermError: stdin or stdout is not a terminal.
    """
    var args = argv()
    var t = open_terminal()
    t.ctrl_c_quits = false
    t.tab_focus = false
    t.set_title("patty keys")
    var lines: list[str] = []
    var colors: list[int] = []
    var n = 0
    var path = args[0] if len(args) > 0 else ""
    while t.frame():
        for e in t.events():
            if e.kind == "kitty" or e.kind == "da":
                continue
            n += 1
            var line = f"{n:5} {e.via:6} {str(e)}"
            line = line + "    raw " + e.raw if e.raw != "" else line
            lines.append(line)
            colors.append(__color(e))
            if path != "":
                match open(path, "a"):
                    case Ok(f):
                        var ff = f
                        ff.write(line + "\n")
                    case Err(_):
                        path = ""
            if e.spec() == "ctrl+q" or e.spec() == "f10":
                t.quit()
        var kitty = "on" if t.kitty == 1 else ("off (legacy keys)" if t.kitty == -1 else "asked...")
        var colors_mode = "true color" if t.truecolor else "256 colors"
        t.label(
            f"patty keys   {t.w}x{t.h}   kitty protocol: {kitty}   {colors_mode}   Ctrl-Q quits",
            Style(attrs = BOLD),
        )
        with b = t.block("events (newest last)"):
            var r = t.region()
            var first = max(0, len(lines) - r.h)
            for i in range(first, len(lines)):
                t.put(0, i - first, lines[i], Style(fg = colors[i]))
