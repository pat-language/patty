"""patty.buffer: a grid of cells, and the bytes that turn one grid into
another on a terminal.

A cell holds a grapheme cluster and its style. A cluster two cells wide
is held by its first cell; the second holds "" (a continuation). Writing
over half of a wide cluster blanks its other half, as a terminal does.

`render` compares the grid drawn (the back buffer) with the grid the
terminal shows (the front buffer) and writes only the cells that differ:
the cursor moves only where a run of unchanged cells is skipped (CUP, or
CUF on the same row), the style (SGR) only where it changes, and the
whole inside one synchronized update (DEC mode 2026), so the terminal
shows the frame at once.
"""

from style import Style, sgr_color, sgr_attrs
from width import graphemes, grapheme_width

class Buffer:
    """A grid of cells, row by row.

    w: its width in cells.
    h: its height in rows.
    text: each cell's cluster (" " when blank, "" for the second half of
    a wide one).
    fg: each cell's text color.
    bg: each cell's background.
    attrs: each cell's attributes.
    link: each cell's hyperlink (OSC 8: its URL, "" for none).
    pen_link: the hyperlink the cells written now take.
    """
    w: int
    h: int
    text: list[str]
    fg: list[int]
    bg: list[int]
    attrs: list[int]
    link: list[str]
    pen_link: str = ""

    def clear(var self, st: Style = Style()):
        """Blank every cell.

        st: the blank cells' style.
        """
        for i in range(self.w * self.h):
            self.text[i] = " "
            self.fg[i] = st.fg
            self.bg[i] = st.bg
            self.attrs[i] = st.attrs
            self.link[i] = ""

    def style_at(self, x: int, y: int) -> Style:
        """A cell's style.

        x: the cell's column.
        y: its row.
        returns: its style (the default one outside the grid).
        """
        if x < 0 or y < 0 or x >= self.w or y >= self.h:
            return Style()
        var i = y * self.w + x
        return Style(self.fg[i], self.bg[i], self.attrs[i])

    def cell(self, x: int, y: int) -> str:
        """A cell's cluster.

        x: the cell's column.
        y: its row.
        returns: its text ("" for the second half of a wide cluster or
        outside the grid).
        """
        if x < 0 or y < 0 or x >= self.w or y >= self.h:
            return ""
        return self.text[y * self.w + x]

    def __blank(var self, i: int):
        """Put a space in a cell, keeping its style.

        i: the cell's index.
        """
        self.text[i] = " "

    def set(var self, x: int, y: int, g: str, gw: int, st: Style) -> int:
        """Write a cluster into a cell (and the next, when wide). A wide
        cluster that does not fit before the right edge is a space.

        x: the cell's column.
        y: its row.
        g: the cluster.
        gw: its width, 1 or 2.
        st: its style.
        returns: the cells written (0 outside the grid).
        """
        if x < 0 or y < 0 or x >= self.w or y >= self.h:
            return 0
        var i = y * self.w + x
        var text = g
        var width = gw
        if width == 2 and x + 1 >= self.w:
            text = " "
            width = 1
        # the cell was the second half of a wide cluster: blank its first
        if self.text[i] == "" and x > 0:
            self.__blank(i - 1)
        # the cell was the first half of a wide cluster: blank its second
        if x + 1 < self.w and self.text[i + 1] == "" and width == 1:
            self.__blank(i + 1)
        self.text[i] = text
        self.fg[i] = st.fg
        self.bg[i] = st.bg
        self.attrs[i] = st.attrs
        self.link[i] = self.pen_link
        if width == 2:
            # the next cell was the first half of another wide cluster
            if x + 2 < self.w and self.text[i + 2] == "":
                self.__blank(i + 2)
            self.text[i + 1] = ""
            self.fg[i + 1] = st.fg
            self.bg[i + 1] = st.bg
            self.attrs[i + 1] = st.attrs
            self.link[i + 1] = self.pen_link
        return width

    def put(var self, x: int, y: int, s: str, st: Style, x0: int = 0, x1: int = -1) -> int:
        """Write a text on one row, cluster by cluster, clipped to the
        columns x0 to x1 (a cluster cut by an edge is left out). A tab is
        a space; other control characters are left out.

        x: the first cell's column.
        y: the row.
        s: the text.
        st: its style.
        x0: the first column written.
        x1: the column after the last written (-1: the grid's width).
        returns: the cells the text takes (the clipped ones included).
        """
        var right = self.w if x1 < 0 else min(x1, self.w)
        var left = max(0, x0)
        var cx = x
        if s.byte_len() == len(s):
            for c in s:
                var g = " " if c == '\t' else str(c)
                if c < ' ' and c != '\t' or c == '':
                    continue
                if cx >= left and cx < right and y >= 0 and y < self.h:
                    var i = y * self.w + cx
                    if self.text[i] == "" and cx > 0:
                        self.__blank(i - 1)
                    if cx + 1 < self.w and self.text[i + 1] == "":
                        self.__blank(i + 1)
                    self.text[i] = g
                    self.fg[i] = st.fg
                    self.bg[i] = st.bg
                    self.attrs[i] = st.attrs
                    self.link[i] = self.pen_link
                cx += 1
            return cx - x
        for g0 in graphemes(s):
            var g = g0
            var gw = grapheme_width(g)
            if g == "\t":
                gw = 1
                g = " "
            if gw == 0:
                continue
            if cx >= left and cx + gw <= right:
                self.set(cx, y, g, gw, st)
            cx += gw
        return cx - x

    def fill(var self, x: int, y: int, w: int, h: int, g: str, st: Style):
        """Fill a rectangle with one single-width cluster.

        x: its left column.
        y: its top row.
        w: its width.
        h: its height.
        g: the cluster (" " to blank).
        st: the style.
        """
        var x0 = max(0, x)
        var y0 = max(0, y)
        var x1 = min(self.w, x + w)
        var y1 = min(self.h, y + h)
        for yy in range(y0, y1):
            for xx in range(x0, x1):
                self.set(xx, yy, g, 1, st)

    def row_text(self, y: int) -> str:
        """A row's text, its trailing blanks left out.

        y: the row.
        returns: the clusters of its cells, the continuations skipped.
        """
        var end = self.w
        while end > 0 and self.text[y * self.w + end - 1] == " ":
            end -= 1
        var parts: list[str] = []
        for x in range(end):
            parts.append(self.text[y * self.w + x])
        return "".join(parts)

    def screen(self) -> str:
        """The grid as text: its rows, trailing blanks left out, joined
        by newlines.

        returns: the text.
        """
        var rows: list[str] = []
        for y in range(self.h):
            rows.append(self.row_text(y))
        return "\n".join(rows)

    def copy_from(var self, o: Buffer):
        """Make this grid the same as another of the same size.

        o: the other grid.
        """
        for i in range(self.w * self.h):
            self.text[i] = o.text[i]
            self.fg[i] = o.fg[i]
            self.bg[i] = o.bg[i]
            self.attrs[i] = o.attrs[i]
            self.link[i] = o.link[i]

def new_buffer(w: int, h: int) -> Buffer:
    """A grid of blank cells in the default style.

    w: its width.
    h: its height.
    returns: the grid.
    """
    var n = max(0, w) * max(0, h)
    var text: list[str] = []
    var fg: list[int] = []
    var bg: list[int] = []
    var at: list[int] = []
    var ln: list[str] = []
    text.reserve(n)
    fg.reserve(n)
    bg.reserve(n)
    at.reserve(n)
    ln.reserve(n)
    for i in range(n):
        text.append(" ")
        fg.append(-1)
        bg.append(-1)
        at.append(0)
        ln.append("")
    return Buffer(max(0, w), max(0, h), text, fg, bg, at, ln)

def __sgr(pen: Style, known: bool, st: Style, truecolor: bool) -> str:
    """The SGR sequence that changes the pen to a style.

    pen: the style the terminal draws with now.
    known: whether the pen is known (else everything is set).
    st: the style wanted.
    truecolor: whether the terminal shows true colors.
    returns: the sequence ("" when the pen is already the style).
    """
    if known and pen.fg == st.fg and pen.bg == st.bg and pen.attrs == st.attrs:
        return ""
    var parts: list[str] = []
    if not known or pen.attrs != st.attrs:
        # an attribute can only be turned off by a reset
        parts.append("0")
        var a = sgr_attrs(st.attrs)
        if a != "":
            parts.append(a)
        if st.fg != -1:
            parts.append(sgr_color(st.fg, false, truecolor))
        if st.bg != -1:
            parts.append(sgr_color(st.bg, true, truecolor))
    else:
        if pen.fg != st.fg:
            parts.append(sgr_color(st.fg, false, truecolor))
        if pen.bg != st.bg:
            parts.append(sgr_color(st.bg, true, truecolor))
    return "\x1b[" + ";".join(parts) + "m"

def __same(a: Buffer, b: Buffer, i: int) -> bool:
    """Whether two grids hold the same cell.

    a: one grid.
    b: the other (of the same size).
    i: the cell's index.
    returns: true when the text and the style are equal.
    """
    return a.text[i] == b.text[i] and a.fg[i] == b.fg[i] and a.bg[i] == b.bg[i] and a.attrs[i] == b.attrs[i] and a.link[i] == b.link[i]

def render(front: var Buffer, back: Buffer, truecolor: bool) -> str:
    """The bytes that make a terminal showing `front` show `back`, and
    `front` updated to it. The terminal's pen is taken as reset when it
    begins and left reset; the cursor is left where the last cell
    written puts it.

    front: what the terminal shows (of back's size).
    back: what it should show.
    truecolor: whether the terminal shows true colors (else true colors
    are written as their nearest palette entries).
    returns: the bytes ("" when the grids are equal).
    """
    var out: list[str] = []
    var cx = -1
    var cy = -1
    # every write ends with the pen reset, and a clear resets it
    var pen = Style()
    var known = true
    # the hyperlink open (OSC 8), "" for none
    var link = ""
    var w = back.w
    for y in range(back.h):
        var x = 0
        while x < w:
            var i = y * w + x
            var t = back.text[i]
            if t == "":
                # the second half of a wide cluster: written with it, or a
                # first half overwritten since (then it is blanked)
                x += 1
                continue
            var gw = 2 if x + 1 < w and back.text[i + 1] == "" else 1
            if __same(front, back, i) and (gw == 1 or __same(front, back, i + 1)):
                x += 1
                continue
            if cy == y and cx >= 0 and cx < x:
                var n = x - cx
                out.append("\x1b[C" if n == 1 else f"\x1b[{n}C")
            elif cy != y or cx != x:
                if cy >= 0 and y == cy + 1 and x == 0:
                    out.append("\r\n")
                else:
                    out.append(f"\x1b[{y + 1};{x + 1}H")
            var st = Style(back.fg[i], back.bg[i], back.attrs[i])
            out.append(__sgr(pen, known, st, truecolor))
            if back.link[i] != link:
                link = back.link[i]
                out.append("\x1b]8;;" + link + "\x1b\\")
            pen = st
            known = true
            out.append(t)
            front.text[i] = t
            front.fg[i] = st.fg
            front.bg[i] = st.bg
            front.attrs[i] = st.attrs
            front.link[i] = link
            if gw == 2:
                front.text[i + 1] = ""
                front.fg[i + 1] = st.fg
                front.bg[i + 1] = st.bg
                front.attrs[i + 1] = st.attrs
                front.link[i + 1] = link
            cx = x + gw
            cy = y
            if cx >= w or (t.byte_len() > 1 and len(t) > 1):
                # the right edge (a pending wrap), or a cluster of several
                # characters whose width the terminal may count otherwise:
                # the next cell is placed explicitly
                cx = -1
                cy = -1
            x += gw
    if len(out) == 0:
        return ""
    if link != "":
        out.append("\x1b]8;;\x1b\\")
    if pen.fg != -1 or pen.bg != -1 or pen.attrs != 0:
        out.append("\x1b[0m")
    return "".join(out)
