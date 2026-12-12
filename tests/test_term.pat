"""patty.term headless: the bytes written (diff, sync, styles, colors),
wide and combining clusters, the terminal restored on drop, the kitty
protocol's negotiation, events reaching the program, resize, focus,
clipboard."""

from patty.term import headless, Terminal, base64, wrap
from patty.style import Style, rgb, BOLD, UNDERLINE, RED
from patty.input import escaped
from std.sync import Arc, Mutex

def __out(t: var Terminal) -> str:
    """What a terminal wrote since the last call, escaped.

    t: the terminal.
    returns: the bytes, `\\x1b` for ESC.
    """
    return escaped(t.take_output())

def __eq(got: str, want: str):
    """Assert two texts equal, both shown when they differ.

    got: the text got.
    want: the text wanted.
    """
    if got != want:
        print("got:  " + got)
        print("want: " + want)
    assert got == want

def test_enter_sequence():
    """Opening writes the modes on, then the kitty query and DA1."""
    var t = headless(10, 2)
    __eq(
        __out(t),
        "\\x1b[?1049h\\x1b[?25l\\x1b[?2004h\\x1b[?1004h\\x1b[?1000h\\x1b[?1002h\\x1b[?1006h\\x1b[H\\x1b[2J\\x1b[?u\\x1b[c",
    )
    var q = headless(10, 2, mouse = false, kitty = 0)
    __eq(__out(q), "\\x1b[?1049h\\x1b[?25l\\x1b[?2004h\\x1b[?1004h\\x1b[H\\x1b[2J")

def test_mouse_motion():
    """Turning the moves on writes mode 1003 with the next frame and adds
    its reset to the restore sequence; off writes the reset and takes it
    out again; a move without a button reaches the program."""
    var t = headless(10, 2)
    __out(t)
    assert not t.restore_sequence().contains("1003")
    t.mouse_motion(true)
    assert t.frame()
    t.flush()
    assert __out(t).contains("\\x1b[?1003h")
    assert t.restore_sequence().starts_with("\x1b[?1003l\x1b[?1006l")
    assert t.enter_sequence().contains("\x1b[?1006h\x1b[?1003h")
    t.mouse_motion(true)
    assert t.frame()
    t.flush()
    assert not __out(t).contains("1003")
    t.send_mouse("move", "none", 4, 1)
    assert t.frame()
    var ms = t.take_events("mouse")
    assert len(ms) == 1 and ms[0].action == "move" and ms[0].x == 4
    t.mouse_motion(false)
    t.flush()
    assert __out(t).contains("\\x1b[?1003l")
    assert not t.restore_sequence().contains("1003")
    # without the mouse, nothing
    var q = headless(10, 2, mouse = false, kitty = 0)
    __out(q)
    q.mouse_motion(true)
    q.flush()
    assert not __out(q).contains("1003")
    assert not q.motion

def test_diff_render():
    """The first frame clears and writes every drawn cell; the second
    writes only the cell that changed (one cursor move, one cell); a frame
    without change writes nothing; each write is one synchronized update."""
    var t = headless(12, 3)
    __out(t)
    assert t.frame()
    t.label("hello")
    t.put(0, 2, "abc", Style(fg = rgb(255, 0, 0), attrs = BOLD))
    t.flush()
    __eq(
        __out(t),
        "\\x1b[?2026h\\x1b[0m\\x1b[H\\x1b[2J\\x1b[1;1Hhello\\x1b[3;1H\\x1b[0;1;38;2;255;0;0mabc\\x1b[0m\\x1b[?25l\\x1b[?2026l",
    )
    assert t.frame()
    t.label("hellO")
    t.put(0, 2, "abc", Style(fg = rgb(255, 0, 0), attrs = BOLD))
    t.flush()
    __eq(__out(t), "\\x1b[?2026h\\x1b[1;5HO\\x1b[?2026l")
    assert t.frame()
    t.label("hellO")
    t.put(0, 2, "abc", Style(fg = rgb(255, 0, 0), attrs = BOLD))
    t.flush()
    __eq(__out(t), "")
    # two changes on a row: a forward move between them, no second CUP;
    # a change on the next row's first cell: CR LF
    assert t.frame()
    t.label("HellO X")
    t.put(0, 1, "z")
    t.put(0, 2, "abc", Style(fg = rgb(255, 0, 0), attrs = BOLD))
    t.flush()
    __eq(__out(t), "\\x1b[?2026h\\x1b[1;1HH\\x1b[5CX\\x0d\\x0az\\x1b[?2026l")

def test_styles_and_colors():
    """Only the colors that change are written; an attribute dropped
    resets; true colors fall back to the 256-color palette."""
    var t = headless(6, 1)
    assert t.frame()
    t.put(0, 0, "a", Style(fg = 1))
    t.put(1, 0, "b", Style(fg = 1, bg = 4))
    t.put(2, 0, "c", Style(fg = 9, attrs = UNDERLINE))
    t.put(3, 0, "d", Style(fg = 200))
    t.flush()
    var s = __out(t)
    assert s.contains("\\x1b[31ma\\x1b[44mb\\x1b[0;4;91mc\\x1b[0;38;5;200md\\x1b[0m")
    var p = headless(4, 1, truecolor = false)
    assert p.frame()
    p.put(0, 0, "x", Style(fg = rgb(255, 0, 0), bg = rgb(128, 128, 128)))
    p.flush()
    assert __out(p).contains("\\x1b[38;5;196;48;5;244mx")
    assert p.style_at(0, 0).fg == rgb(255, 0, 0)

def test_wide_and_combining():
    """A wide cluster takes two cells (the second ""), a combining mark
    joins its letter; writing over half of a wide cluster blanks the other
    half; after a cluster of several characters the next cell is placed
    explicitly."""
    var t = headless(10, 2)
    assert t.frame()
    assert t.put(0, 0, "日本éx") == 6
    assert t.cell(0, 0) == "日" and t.cell(1, 0) == "" and t.cell(4, 0) == "é"
    assert t.put(0, 1, "a👍🏽b") == 4
    assert t.screen() == "日本éx\na👍🏽b"
    t.flush()
    var s = __out(t)
    assert s.contains("\\x1b[1;1H日本é\\x1b[1;6Hx")
    assert s.contains("x\\x0d\\x0aa👍🏽\\x1b[2;4Hb")
    # half of 本 overwritten: its first half blanked
    assert t.frame()
    t.put(0, 0, "日本éx")
    t.put(0, 1, "a👍🏽b")
    t.put(3, 0, "Z")
    assert t.screen().split("\n")[0] == "日 Zéx"
    t.flush()
    __eq(__out(t), "\\x1b[?2026h\\x1b[1;3H Z\\x1b[?2026l")
    # a wide cluster that does not fit before the edge is a space
    assert t.frame()
    t.put(9, 0, "日")
    assert t.cell(9, 0) == " "

def test_restore_on_drop():
    """Dropping the terminal writes the restore sequence: the kitty flags
    popped (when pushed), mouse, focus and paste off, the pen reset, the
    cursor shown, the alternate screen left."""
    var t = headless(10, 2)
    var sink = t.output_sink()
    __out(t)
    t.send_bytes("\x1b[?0u\x1b[?62;22c")
    assert t.frame()
    t.flush()
    __eq(__out(t), "\\x1b[?2026h\\x1b[0m\\x1b[H\\x1b[2J\\x1b[?25l\\x1b[>1u\\x1b[?2026l")
    del t
    assert escaped(sink.lock().get()) == "\\x1b[<u\\x1b[?1006l\\x1b[?1002l\\x1b[?1000l\\x1b[?1004l\\x1b[?2004l\\x1b[0m\\x1b[?25h\\x1b[?1049l"

def test_no_kitty_fallback():
    """A terminal that answers DA1 but not the kitty query (tmux, mosh)
    gets xterm's modifyOtherKeys instead, reset at the end; nothing pushed
    or popped. tmux then sends Shift+Enter as CSI u, read as such."""
    var t = headless(10, 2)
    var sink = t.output_sink()
    t.send_bytes("\x1b[?62;22c")
    assert t.frame()
    t.flush()
    var o = __out(t)
    assert o.contains("\\x1b[>4;1m")
    assert not o.contains("\\x1b[>1u")
    t.send_bytes("\x1b[13;2u")
    assert t.frame()
    var keys = t.take_events("key")
    assert len(keys) == 1 and keys[0].spec() == "shift+enter"
    del t
    assert escaped(sink.lock().get()) == "\\x1b[>4m\\x1b[?1006l\\x1b[?1002l\\x1b[?1000l\\x1b[?1004l\\x1b[?2004l\\x1b[0m\\x1b[?25h\\x1b[?1049l"

def test_restore_on_error():
    """An error leaving the function that owns the terminal restores it
    (its drop runs while the error unwinds)."""
    var sinks: list[Arc[Mutex[str]]] = []
    try:
        __fail(sinks)
    except ValueError:
        pass
    assert escaped(sinks[0].lock().get()).ends_with("\\x1b[?25h\\x1b[?1049l")

class ValueError:
    """A failure.

    detail: why.
    """
    detail: str

    @trait(Error)
    def message(self) -> str:
        """The message.

        returns: the detail.
        """
        return self.detail

def __fail(sinks: var list[Arc[Mutex[str]]]) throws ValueError:
    """Open a terminal, draw a frame, then fail.

    sinks: the terminal's output sink is appended.
    throws ValueError: always.
    """
    var t = headless(4, 1)
    sinks.append(t.output_sink())
    assert t.frame()
    t.label("x")
    raise ValueError("boom")

def test_events_and_keys():
    """Raw bytes reach the program as events; `key` matches a spec and
    takes the key; Ctrl-C ends the loop."""
    var t = headless(10, 2)
    t.send_bytes("q\x1b[1;5A\x1b[<0;3;2M")
    assert t.frame()
    var es = t.events()
    assert len(es) == 3
    assert str(es[1]) == "key ctrl+up"
    assert t.key("ctrl+up")
    assert not t.key("ctrl+up")
    assert t.key("q")
    assert t.clicked(t.area())
    t.send("ctrl+c")
    assert not t.frame()
    assert not t.frame()

def test_resize():
    """A resize event takes the new size and redraws every cell."""
    var t = headless(10, 2)
    assert t.frame()
    t.label("abc")
    t.flush()
    __out(t)
    t.resize(5, 3)
    assert t.frame()
    assert t.size() == (5, 3)
    t.label("abcdefgh")
    assert t.screen() == "abcde\n\n"
    t.flush()
    assert __out(t).starts_with("\\x1b[?2026h\\x1b[0m\\x1b[H\\x1b[2J\\x1b[1;1Habcde")

def test_focus_cycle():
    """Tab and Shift-Tab move the focus among the focusable widgets."""
    var t = headless(20, 6)
    var a = ""
    var b = ""
    for f in range(4):
        assert t.frame()
        a = t.input("a", a)
        b = t.input("b", b)
        if f == 0:
            assert t.focused("a")
            t.send("tab")
            t.send_text("hi")
        if f == 1:
            assert t.focused("b")
            t.send("shift+tab")
            t.send_text("yo")
    assert a == "yo" and b == "hi"

def test_clipboard_and_title():
    """`copy` writes OSC 52 with the text in base64; `set_title` OSC 2."""
    assert base64("hello") == "aGVsbG8="
    assert base64("é!") == "w6kh"
    var t = headless(4, 1)
    __out(t)
    assert t.frame()
    t.copy("hello")
    t.set_title("patty")
    t.flush()
    var s = __out(t)
    assert s.contains("\\x1b]52;c;aGVsbG8=\\x07\\x1b]2;patty\\x07")

def test_wrap():
    """Lines cut between words, a long word cut at the edge, newlines
    kept."""
    assert wrap("the quick brown fox", 10) == ["the quick", "brown fox"]
    assert wrap("abcdefghij", 4) == ["abcd", "efgh", "ij"]
    assert wrap("a\nb c", 10) == ["a", "b c"]
    assert wrap("日本語の文", 4) == ["日本", "語の", "文"]

def test_color_scheme():
    """With a color scheme, a cell's default colors are written as the
    scheme's defaults and a basic palette entry as the scheme's entry;
    a true color stays."""
    var t = headless(4, 1)
    __out(t)
    var cs: list[int] = [rgb(1, 2, 3), rgb(4, 5, 6)]
    for i in range(16):
        cs.append(rgb(100 + i, 0, 0))
    t.colors = cs
    assert t.frame()
    t.put(0, 0, "a", Style(fg = RED))
    t.put(1, 0, "b", Style(fg = rgb(9, 9, 9)))
    t.flush()
    var o = __out(t)
    print(o)
    assert o.contains("38;2;101;0;0;48;2;4;5;6ma")
    assert o.contains("38;2;9;9;9mb")
    assert o.contains("38;2;1;2;3m  ")

def test_hyperlinks():
    """A text drawn as a hyperlink is written inside OSC 8 and the link
    closed after it; a frame without change writes nothing; the link
    going away rewrites the cells."""
    var t = headless(12, 1)
    __out(t)
    assert t.frame()
    t.put(0, 0, "a ")
    t.put_link(2, 0, "go", "https://x.org/")
    t.put(4, 0, " b")
    t.flush()
    var o = __out(t)
    print(o)
    assert o.contains("\\x1b]8;;https://x.org/\\x1b\\\\go")
    assert o.contains("\\x1b]8;;\\x1b\\\\b")
    assert t.frame()
    t.put(0, 0, "a ")
    t.put_link(2, 0, "go", "https://x.org/")
    t.put(4, 0, " b")
    t.flush()
    __eq(__out(t), "")
    assert t.frame()
    t.put(0, 0, "a go b")
    t.flush()
    var o2 = __out(t)
    assert o2.contains("go")
    assert not o2.contains("https")
