"""patty.term's widgets and containers, headless: text snapshots of the
screen, and what each widget answers to keys and the mouse."""

from patty.term import headless, Terminal
from patty.style import Style, BOLD, REVERSE
from patty.layout import Rect, fixed, fraction, percent

def __eq(got: str, want: str):
    """Assert two texts equal, both shown when they differ.

    got: the text got.
    want: the text wanted.
    """
    if got != want:
        print("got:\n" + got)
        print("want:\n" + want)
    assert got == want

def test_block_label_paragraph():
    """A block's border and title, labels inside it, a wrapped paragraph."""
    var t = headless(20, 7)
    assert t.frame()
    with b = t.block("Title"):
        assert b.rect == Rect(1, 1, 18, 5)
        t.label("hello", Style(attrs = BOLD))
        var n = t.paragraph("the quick brown fox jumps over the dog")
        assert n == 3
    __eq(
        t.screen(),
        "┌ Title ───────────┐\n│hello             │\n│the quick brown   │\n│fox jumps over the│\n│dog               │\n│                  │\n└──────────────────┘",
    )
    assert t.style_at(1, 1).attrs == BOLD
    assert t.style_at(0, 0).attrs == 0

def test_rows_columns_splits():
    """Rows put widgets side by side, splits give each child a part."""
    var t = headless(20, 4)
    assert t.frame()
    with s = t.split_cols([fixed(6), fraction(1)], 1):
        with c = t.column():
            t.label("left")
            t.label("side")
        with r = t.split_rows([fixed(1), fraction(1)]):
            with w = t.row():
                t.label("a")
                t.label("b")
                t.label("c")
            t.label("below")
    __eq(t.screen(), "left   a b c\nside   below\n\n")

def test_put_clipped_and_cursor():
    """`put` draws relative to the container, clipped to it; `set_cursor`
    shows the cursor there after the frame."""
    var t = headless(10, 3)
    assert t.frame()
    with a = t.at(Rect(2, 1, 4, 1)):
        assert t.put(0, 0, "abcdef") == 6
        t.put(0, 1, "never")
        t.set_cursor(1, 0)
    __eq(t.screen(), "\n  abcd\n")
    t.flush()
    var out = t.take_output()
    assert out.ends_with("\x1b[2;4H\x1b[?25h\x1b[?2026l")

def test_list():
    """Keys move the selection when the list has the focus; a click
    selects; the wheel scrolls; the selection stays shown."""
    var items = ["zero", "one", "two", "three", "four", "five", "six"]
    var t = headless(12, 3)
    var sel = 0
    assert t.frame()
    sel = t.list("l", items, sel)
    __eq(t.screen(), "> zero     █\n  one      │\n  two      │")
    t.send("down")
    t.send("down")
    t.send("down")
    assert t.frame()
    sel = t.list("l", items, sel)
    assert sel == 3
    __eq(t.screen(), "  one      █\n  two      │\n> three    │")
    t.send("end")
    assert t.frame()
    sel = t.list("l", items, sel)
    assert sel == 6
    __eq(t.screen(), "  four     │\n  five     │\n> six      █")
    t.send_mouse("press", "left", 3, 0)
    assert t.frame()
    sel = t.list("l", items, sel)
    assert sel == 4
    t.send_mouse("press", "wheel_up", 3, 0)
    assert t.frame()
    sel = t.list("l", items, sel)
    assert sel == 4
    __eq(t.screen(), "  one      █\n  two      │\n  three    │")
    t.send("home")
    assert t.frame()
    sel = t.list("l", items, sel)
    assert sel == 0
    assert t.style_at(0, 0).attrs == REVERSE

def test_input():
    """Typing inserts at the cursor; left, home, backspace, delete,
    ctrl+w, ctrl+u, ctrl+k edit; a paste inserts (newlines as spaces); a
    click places the cursor; the cursor is shown where it is."""
    var t = headless(20, 1)
    var v = ""
    assert t.frame()
    v = t.input("name", v, placeholder = "your name")
    __eq(t.screen(), "your name")
    t.send_text("helo")
    assert t.frame()
    v = t.input("name", v)
    assert v == "helo"
    t.send("left")
    t.send_text("l")
    t.send("end")
    t.send_paste(" big\nworld")
    assert t.frame()
    v = t.input("name", v)
    assert v == "hello big world"
    assert t.cursor_x == 15
    t.send("ctrl+w")
    t.send("home")
    t.send("delete")
    t.send("ctrl+k")
    t.send_text("ab cd")
    assert t.frame()
    v = t.input("name", v)
    assert v == "ab cd"
    t.send_mouse("press", "left", 2, 0)
    t.send_text("X")
    assert t.frame()
    v = t.input("name", v)
    assert v == "abX cd"
    t.send("ctrl+u")
    t.send("backspace")
    assert t.frame()
    v = t.input("name", v)
    assert v == " cd"
    __eq(t.screen(), " cd")

def test_input_scrolls():
    """A text longer than the field scrolls to show the cursor; wide
    clusters count two cells."""
    var t = headless(6, 1)
    var v = "日本語テキスト"
    assert t.frame()
    v = t.input("w", v)
    t.flush()
    assert t.frame()
    v = t.input("w", v)
    # 5 cells for the text, the last for the cursor after it
    __eq(t.screen(), "スト")
    assert t.cursor_x == 4

def test_gauge():
    """A bar filled to its fraction, with eighths at its edge, its label
    centered."""
    var t = headless(10, 2)
    assert t.frame()
    t.gauge(0.5, "half")
    t.gauge(0.33)
    __eq(t.screen(), "███half░░░\n███▎░░░░░░")

def test_table():
    """A header, rows in columns, the selected row marked; keys move it."""
    var t = headless(16, 4)
    var sel = 0
    var rows = [["a", "1"], ["b", "22"], ["c", "333"], ["d", "4"]]
    assert t.frame()
    sel = t.table("t", ["key", "value"], rows, [fixed(4), fraction(1)], sel)
    __eq(t.screen(), "  key  value\n> a    1       █\n  b    22      █\n  c    333     │")
    t.send("down")
    t.send("down")
    t.send("down")
    assert t.frame()
    sel = t.table("t", ["key", "value"], rows, [fixed(4), fraction(1)], sel)
    assert sel == 3
    __eq(t.screen(), "  key  value\n  b    22      │\n  c    333     █\n> d    4       █")
    t.send_mouse("press", "left", 1, 1)
    assert t.frame()
    sel = t.table("t", ["key", "value"], rows, [fixed(4), fraction(1)], sel)
    assert sel == 1

def test_button():
    """A click presses a button (and focuses it), enter presses the
    focused one, once."""
    var t = headless(20, 1)
    var n = 0
    for f in range(4):
        assert t.frame()
        with r = t.row():
            if t.button("OK"):
                n += 1
            if t.button("Cancel"):
                n += 10
        if f == 0:
            t.send_mouse("press", "left", 8, 0)
        if f == 1:
            t.send("enter")
    __eq(t.screen(), "[ OK ] [ Cancel ]")
    assert n == 20

def test_tabs():
    """A click selects a tab, a click on its × closes it, two quick clicks
    on a title are a double click, left and right move the selection;
    the bar scrolls to show the selected tab, and back once it is wide
    enough."""
    var titles = ["main.pat", "util.pat", "README.md"]
    var t = headless(40, 1)
    var sel = 0
    assert t.frame()
    var r = t.tabs("tabs", titles, sel, true)
    __eq(t.screen(), " main.pat × │ util.pat × │ README.md × │")
    t.send_mouse("press", "left", 15, 0)
    assert t.frame()
    r = t.tabs("tabs", titles, sel, true)
    sel = r.selected
    assert sel == 1 and r.closed == -1
    t.send_mouse("press", "left", 37, 0)
    assert t.frame()
    r = t.tabs("tabs", titles, sel, true)
    assert r.closed == 2 and r.selected == 1 and r.double == -1
    # two quick clicks on one title: a double click
    t.send_mouse("press", "left", 4, 0)
    assert t.frame()
    r = t.tabs("tabs", titles, sel, true)
    assert r.selected == 0 and r.double == -1
    t.send_mouse("press", "left", 4, 0)
    assert t.frame()
    r = t.tabs("tabs", titles, sel, true)
    assert r.double == 0
    t.send("right")
    assert t.frame()
    r = t.tabs("tabs", titles, sel, true)
    assert r.selected == 2
    # a narrow bar: the selected tab shown, the first ones scrolled out
    var u = headless(16, 1)
    assert u.frame()
    var q = u.tabs("tabs", titles, 2)
    __eq(u.screen(), "<README.md │")
    assert q.selected == 2
    # the bar widened: the tabs scrolled out come back
    u.resize(40, 1)
    assert u.frame()
    q = u.tabs("tabs", titles, 2)
    __eq(u.screen(), " main.pat │ util.pat │ README.md │")

def test_tabs_drag():
    """A title pressed, dragged and released over another tab moves its
    tab there: while dragged it shows reversed with a `┃` where it lands;
    a click (press and release on one tab) still selects, two are still a
    double click, a drag is not the first click of one; the × still
    closes and does not start a drag."""
    var titles = ["main.pat", "util.pat", "README.md"]
    var t = headless(40, 1)
    var sel = 0
    assert t.frame()
    var r = t.tabs("tabs", titles, sel, true)
    # main.pat dragged over README.md: not moved yet, the marker after it
    t.send_mouse("press", "left", 4, 0)
    t.send_mouse("drag", "left", 30, 0)
    assert t.frame()
    r = t.tabs("tabs", titles, sel, true)
    assert r.moved == -1 and r.selected == 0 and r.double == -1
    sel = r.selected
    __eq(t.screen(), " main.pat × │ util.pat × │ README.md × ┃")
    assert t.style_at(2, 0).fg == t.accent
    # released: it takes README.md's place, drawn in the new order
    t.send_mouse("release", "left", 31, 0)
    assert t.frame()
    r = t.tabs("tabs", titles, sel, true)
    assert r.moved == 0 and r.to == 2 and r.selected == 2
    __eq(t.screen(), " util.pat × │ README.md × │ main.pat × │")
    assert t.style_at(30, 0).fg != t.accent
    titles = ["util.pat", "README.md", "main.pat"]
    sel = r.selected
    # a press right after on the moved tab is a first click, not a double
    t.send_mouse("press", "left", 30, 0)
    t.send_mouse("release", "left", 30, 0)
    assert t.frame()
    r = t.tabs("tabs", titles, sel, true)
    assert r.double == -1 and r.moved == -1 and r.selected == 2
    # leftward: README.md dragged onto util.pat, the marker before it
    t.send_mouse("press", "left", 16, 0)
    t.send_mouse("drag", "left", 2, 0)
    assert t.frame()
    r = t.tabs("tabs", titles, sel, true)
    sel = r.selected
    assert sel == 1 and r.moved == -1
    __eq(t.screen(), "┃util.pat × │ README.md × │ main.pat × │")
    # dragged back to its place: no move, the marker gone
    t.send_mouse("drag", "left", 20, 0)
    t.send_mouse("release", "left", 20, 0)
    assert t.frame()
    r = t.tabs("tabs", titles, sel, true)
    assert r.moved == -1 and r.selected == 1
    __eq(t.screen(), " util.pat × │ README.md × │ main.pat × │")
    # a second click: the double click survives the release between
    t.send_mouse("press", "left", 18, 0)
    t.send_mouse("release", "left", 18, 0)
    assert t.frame()
    r = t.tabs("tabs", titles, sel, true)
    assert r.double == 1 and r.moved == -1
    # released past the last tab: it becomes the last
    t.send_mouse("press", "left", 2, 0)
    t.send_mouse("drag", "left", 39, 0)
    t.send_mouse("release", "left", 39, 0)
    assert t.frame()
    r = t.tabs("tabs", titles, sel, true)
    assert r.moved == 0 and r.to == 2 and r.selected == 2
    titles = ["README.md", "main.pat", "util.pat"]
    sel = 2
    # a release taken elsewhere: the next buttonless move ends the drag
    t.send_mouse("press", "left", 2, 0)
    t.send_mouse("drag", "left", 30, 0)
    assert t.frame()
    r = t.tabs("tabs", titles, sel, true)
    sel = r.selected
    assert sel == 0 and t.style_at(2, 0).fg == t.accent
    t.send_mouse("move", "none", 30, 0)
    t.send_mouse("release", "left", 30, 0)
    assert t.frame()
    r = t.tabs("tabs", titles, sel, true)
    assert r.moved == -1 and r.selected == 0
    __eq(t.screen(), " README.md × │ main.pat × │ util.pat × │")
    assert t.style_at(2, 0).fg != t.accent
    sel = 2
    # the × closes and starts no drag
    t.send_mouse("press", "left", 11, 0)
    t.send_mouse("drag", "left", 30, 0)
    t.send_mouse("release", "left", 30, 0)
    assert t.frame()
    r = t.tabs("tabs", titles, sel, true)
    assert r.closed == 0 and r.moved == -1 and r.selected == 2

def test_drag_split():
    """A split's border dragged with the mouse resizes its parts; a size of
    0 hides the first part and a drag brings it back; the ratio form."""
    var t = headless(20, 3)
    var side = 6
    for f in range(4):
        assert t.frame()
        with s = t.drag_split("main", side):
            side = s.size
            t.label("side")
            t.label("main")
        if f == 0:
            __eq(t.screen(), "side  │main\n      │\n      │")
            t.send_mouse("press", "left", 6, 1)
            t.send_mouse("drag", "left", 9, 1)
        if f == 1:
            assert side == 9
            __eq(t.screen(), "side     │main\n         │\n         │")
            t.send_mouse("drag", "left", 0, 1)
            t.send_mouse("release", "left", 0, 1)
        if f == 2:
            assert side == 0
            __eq(t.screen(), "│main\n│\n│")
            # a drag elsewhere than on the border moves nothing
            t.send_mouse("press", "left", 5, 1)
            t.send_mouse("drag", "left", 8, 1)
    assert side == 0
    # rows, and the ratio form
    var u = headless(10, 11)
    var ratio = 0.5
    for f in range(3):
        assert u.frame()
        with s = u.drag_split_ratio("v", ratio, true):
            ratio = s.ratio
            u.label("top")
            u.label("bottom")
        if f == 0:
            assert u.screen().split("\n")[5] == "──────────"
            u.send_mouse("press", "left", 3, 5)
            u.send_mouse("release", "left", 3, 2)
    assert ratio == 0.2
    assert u.screen().split("\n")[2] == "──────────"

def test_take_events():
    """`take_events` hands over what the widgets left, once: keys of a
    kind, mouse events inside a rectangle."""
    var t = headless(20, 4)
    t.send("a")
    t.send("down")
    t.send_mouse("press", "left", 2, 1)
    t.send_mouse("press", "left", 15, 3)
    t.send_paste("p")
    assert t.frame()
    assert t.key("down")
    var keys = t.take_events("key")
    assert len(keys) == 1
    assert str(keys[0]) == "key a"
    assert len(t.take_events("key")) == 0
    var ms = t.take_events("mouse", Rect(0, 0, 10, 2))
    assert len(ms) == 1
    assert str(ms[0]) == "mouse press left 2,1"
    var rest = t.take_events("")
    assert len(rest) == 2
    assert str(rest[0]) == "mouse press left 15,3"
    assert str(rest[1]) == "paste \"p\""

def test_wake_fd_headless():
    """A headless terminal has no wake pipe."""
    var t = headless(4, 2)
    assert t.wake_fd() == -1
