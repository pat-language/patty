"""patty's demo: every widget, a split the mouse resizes, tabs, a live
gauge. Tab moves the focus, q or Ctrl-C quits, c copies the selected
file's name to the clipboard (OSC 52).

    cd examples && pat run demo.pat
    patc demo.pat -o demo.bin && ./demo.bin
"""

from patty.term import open_terminal, TermError
from patty.style import Style, rgb, BOLD, DIM, ITALIC, CYAN, GRAY, YELLOW
from patty.layout import fixed, fraction

def main() throws TermError:
    """Run the demo until q or Ctrl-C.

    throws TermError: stdin or stdout is not a terminal.
    """
    var t = open_terminal()
    t.set_title("patty demo")
    # the gauge moves: a frame at least every 100 ms
    t.wait_ms = 100
    var files = [
        "main.pat",
        "term.pat",
        "buffer.pat",
        "input.pat",
        "width.pat",
        "layout.pat",
        "style.pat",
        "README.md",
        "日本語.txt",
        "emoji 🎉.md",
    ]
    var sel = 0
    var side = 24
    var tab = 0
    var tabs = ["Widgets", "Table", "About"]
    var name = ""
    var greeting = "type a name, then enter"
    var progress = 0.0
    var row = 0
    var status = "Tab: focus   drag the border: resize   c: copy   q: quit"
    while t.frame():
        progress += 0.01
        if progress > 1.0:
            progress = 0.0
        with outer = t.split_rows([fraction(1), fixed(1)]):
            with s = t.drag_split("side", side):
                side = s.size
                with b = t.block("Files", focused = t.focused("files")):
                    sel = t.list("files", files, sel)
                with main = t.column():
                    var r = t.tabs("tabs", tabs, tab)
                    tab = r.selected
                    with b2 = t.block(tabs[tab]):
                        if tab == 0:
                            t.label("Selected: " + files[sel], Style(attrs = BOLD))
                            t.space()
                            with line = t.row():
                                t.label("Name:")
                                name = t.input("name", name, 20, "your name")
                            if t.focused("name") and t.key("enter"):
                                greeting = "hello, " + name + "!"
                            t.label(greeting, Style(fg = YELLOW, attrs = ITALIC))
                            t.space()
                            t.gauge(progress, f"{int(progress * 100.0)}%", 4)
                            t.space()
                            t.paragraph(
                                "patty draws a grid of cells and writes only the cells that change, inside one synchronized update. Wide characters (日本語, 🎉) take two cells, combining marks (é) none.",
                                Style(fg = rgb(180, 180, 180)),
                            )
                            with buttons = t.row():
                                if t.button("Reset"):
                                    progress = 0.0
                                    name = ""
                                if t.button("Quit"):
                                    t.quit()
                        elif tab == 1:
                            var rows: list[list[str]] = []
                            for i in range(len(files)):
                                rows.append([files[i], str(i * 137 % 1000), "rw-r--r--"])
                            row = t.table(
                                "table",
                                ["name", "size", "mode"],
                                rows,
                                [fraction(2), fixed(6), fixed(10)],
                                row,
                            )
                        else:
                            t.paragraph(
                                "patty: terminal user interfaces for pat. Immediate-mode widgets, a diff renderer, true color with a 256-color fallback, the kitty keyboard protocol when the terminal has it, legacy keys everywhere (mosh, tmux).",
                            )
            t.label(status, Style(fg = GRAY))
        if t.key("q") and not t.focused("name"):
            t.quit()
        if t.key("c") and not t.focused("name"):
            t.copy(files[sel])
            status = "copied " + files[sel]
