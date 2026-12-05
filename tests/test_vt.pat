"""patty.vt: the emulator (each expectation is what alacritty_terminal
0.26 shows for the same bytes: tools/vt_replay compares the two on
recorded and random streams)."""

from patty.vt import Vt, new_vt, M_ALT_SCREEN, M_BRACKETED_PASTE, M_SGR_MOUSE, M_MOUSE_DRAG, M_KITTY_SHIFT

def __vt(cols: int, rows: int, s: str) -> Vt:
    """A terminal fed some text.

    cols: its columns.
    rows: its lines.
    s: the text.
    returns: the terminal.
    """
    var v = new_vt(cols, rows, 100)
    v.feed_text(s)
    return v

def __lines(v: Vt) -> list[str]:
    """The visible lines' text, the runs' headers left out.

    v: the terminal.
    returns: a text per row.
    """
    var out: list[str] = []
    for row in v.render().split("\n"):
        var text = ""
        for p in row.split("\x01"):
            var k = p.find("\x02")
            text = text + (p if k < 0 else p.byte_slice(k + 1, p.byte_len()))
        out.append(text)
    return out

def test_prints_and_wraps():
    """Text, a CR LF, a line that wraps; the cursor after it."""
    var v = __vt(10, 4, "ab\r\ncdefghijklm")
    assert v.render() == "\x010,-1,-1,0\x02ab\n\x010,-1,-1,0\x02cdefghijkl\n\x010,-1,-1,0\x02m\n", v.render()
    assert v.cursor() == 2 * 65536 + 1

def test_colors_and_attributes():
    """16, 256 and true colors, bold and reverse, a reset."""
    var v = __vt(20, 2, "\x1b[1;31ma\x1b[38;5;200;48;2;1;2;3mb\x1b[7mc\x1b[0md")
    assert v.render() == "\x010,1,-1,1\x02a\x011,200,16843267,1\x02b\x012,200,16843267,33\x02c\x013,-1,-1,0\x02d\n", v.render()

def test_erase_takes_the_background():
    """An erased line keeps the cursor's background (BCE), and a render
    shows its blank cells."""
    var v = __vt(6, 2, "abc\x1b[44m\r\x1b[K")
    assert v.render() == "\x010,-1,4,0\x02      \n", v.render()

def test_scroll_region_and_history():
    """Lines leave through the top into the history; a region scrolls
    alone, its lines lost."""
    var v = __vt(5, 3, "1\r\n2\r\n3\r\n4")
    assert __lines(v) == ["2", "3", "4"], str(__lines(v))
    assert v.history_size() == 1
    v.feed_text("\x1b[2;3r\x1b[3;1H\n")
    assert __lines(v) == ["2", "4", ""], str(__lines(v))
    assert v.history_size() == 1
    assert v.scroll(5, false) == 1
    assert __lines(v)[0] == "1"

def test_alternate_screen():
    """The alternate screen starts blank and gives the primary back."""
    var v = __vt(8, 2, "main")
    v.feed_text("\x1b[?1049h\x1b[HALT")
    assert __lines(v) == ["ALT", ""], str(__lines(v))
    assert (v.mode & M_ALT_SCREEN) != 0
    v.feed_text("\x1b[?1049l")
    assert __lines(v) == ["main", ""], str(__lines(v))
    assert (v.mode & M_ALT_SCREEN) == 0

def test_wide_and_combining_characters():
    """A wide character takes two cells (wrapping whole at a line's end),
    a combining mark joins the character before it."""
    var v = __vt(5, 2, "abcd中é")
    assert __lines(v) == ["abcd", "中é"], str(__lines(v))
    assert v.cursor() == 1 * 65536 + 3

def test_reports():
    """DA, DSR, the window size, DECRQM, a color query (a dark theme's
    background), the kitty keyboard flags."""
    var v = __vt(
        10,
        4,
        "ab\x1b[c\x1b[>c\x1b[6n\x1b[18t\x1b[?2004h\x1b[?2004$p\x1b]11;?\x07\x1b[>1u\x1b[?u",
    )
    var r = v.take_replies()
    assert r == "\x1b[?6c\x1b[>0;2600;1c\x1b[1;3R\x1b[8;4;10t\x1b[?2004;1$y\x1b]11;rgb:1c1c/1c1c/1c1c\x07\x1b[?1u", r
    assert (v.mode & M_BRACKETED_PASTE) != 0
    assert ((v.mode >> M_KITTY_SHIFT) & 31) == 1
    v.feed_text("\x1b[?1002;1006h")
    assert (v.mode & M_MOUSE_DRAG) != 0 and (v.mode & M_SGR_MOUSE) != 0

def test_title_and_clipboard():
    """OSC 0 sets the title; OSC 52 copies (a text that is not base64 is
    refused)."""
    var v = __vt(10, 2, "\x1b]0;my title\x07\x1b]52;c;Y29waWVk\x07")
    assert v.title == "my title"
    assert v.take_clipboard() == "copied"
    v.feed_text("\x1b]52;c;!!\x07")
    assert v.take_clipboard() == ""

def test_synchronized_update():
    """What comes between CSI ? 2026 h and l shows at once, at its end."""
    var v = __vt(10, 2, "a\x1b[?2026hb")
    assert __lines(v)[0] == "a"
    assert v.syncing()
    v.feed_text("c\x1b[?2026l")
    assert __lines(v)[0] == "abc"
    assert not v.syncing()

def test_reflow_on_resize():
    """A wrapped line joins when the width grows; when it shrinks, the
    lines above the cursor's go to the history to keep it on the
    screen."""
    var v = __vt(4, 3, "abcdef")
    assert __lines(v) == ["abcd", "ef", ""], str(__lines(v))
    v.resize(8, 3)
    assert __lines(v) == ["abcdef", "", ""], str(__lines(v))
    assert v.cursor() == 6
    v.resize(3, 3)
    assert __lines(v) == ["def", "", ""], str(__lines(v))
    assert v.history_size() == 1 and v.cursor() == 2

def test_selection_and_history_text():
    """A dragged selection, a word, a line; the history as text."""
    var v = __vt(12, 2, "hello world\r\nnext")
    v.select(0, 2, 0)
    v.select(1, 7, 0)
    assert v.selection() == "llo wo", v.selection()
    v.select(3, 8, 0)
    assert v.selection() == "world", v.selection()
    v.select(4, 1, 1)
    assert v.selection() == "next\n", v.selection()
    assert v.history() == "\x1b[0mhello world\x1b[0m\r\n\x1b[0mnext\x1b[0m\r\n", v.history()
