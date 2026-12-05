"""patty.vt: a terminal emulator, the screen a program draws on a
pseudo-terminal (std.pty) kept as cells.

`Vt.feed` takes the program's bytes: a VT parser (the DEC ANSI parser's
states, UTF-8, CSI with subparameters, OSC, DCS and the strings skipped)
drives the xterm subset alacritty_terminal 0.26 implements, and does what
it does, so a screen reads the same cell for cell: cursor moves, erases,
inserts and deletes, scroll regions, tab stops, the line-drawing
charset, insert and origin modes, autowrap with wide characters and
zero-width ones, SGR (16, 256 and true colors), the alternate screen,
the mouse, focus, bracketed-paste and kitty keyboard modes, title, OSC
52 copies, color queries (OSC 4, 10, 11), synchronized updates (DEC mode
2026: what comes between `CSI ? 2026 h` and `l` is applied at once),
the device reports (DA, DSR, DECRQM, the window size). The history keeps
`history` lines; a change of width reflows the lines that wrapped.

What a program asks for (reports) is in `take_replies`, to write back
to it. A cell's style is patty's (`DEFAULT` -1, a palette index, or a
true color), its attributes patty's `BOLD`, `DIM`, `ITALIC`,
`UNDERLINE`, `REVERSE`, `STRIKE`.
"""

from width import char_width
from std.crypto import b64decode, decode_utf8, encode_utf8

# a cell's flags (the bits above the colors of its packed style)
F_BOLD = 1
F_DIM = 2
F_ITALIC = 4
F_UNDER = 8
F_INVERSE = 32
F_STRIKE = 64
F_HIDDEN = 128
F_WRAP = 256
F_WIDE = 512
F_SPACER = 1024
F_LEAD = 2048
# the attributes a render reports (bold, dim, italic, underline,
# inverse, strike)
ATTRS = 111
# what keeps a cell from being empty (alacritty's Cell::is_empty)
F_NOT_EMPTY = 8 | 32 | 64 | 256 | 1024 | 2048
FL_SHIFT = 50
BG_SHIFT = 25
CODE_MASK = 33554431
COLORS_MASK = 1125899906842623

# the modes (alacritty's TermMode bits)
M_SHOW_CURSOR = 1
M_APP_CURSOR = 2
M_APP_KEYPAD = 4
M_MOUSE_CLICK = 8
M_BRACKETED_PASTE = 16
M_SGR_MOUSE = 32
M_MOUSE_MOTION = 64
M_LINE_WRAP = 128
M_LNM = 256
M_ORIGIN = 512
M_INSERT = 1024
M_FOCUS = 2048
M_ALT_SCREEN = 4096
M_MOUSE_DRAG = 8192
M_UTF8_MOUSE = 16384
M_ALT_SCROLL = 32768
M_URGENCY = 131072
M_KITTY_SHIFT = 18
M_KITTY = 8126464
M_MOUSE_MODE = 8 | 64 | 8192
M_DEFAULT = 1 | 128 | 32768 | 131072

RGB_BIT = 16777216
SYNC_TIMEOUT = 0.15
SYNC_MAX = 2097152
SEMANTIC_ESCAPES = ",│`|:\"' ()[]{}<>\t"

# the parser's states
S_GROUND = 0
S_ESC = 1
S_ESC_INTER = 2
S_CSI_ENTRY = 3
S_CSI_PARAM = 4
S_CSI_INTER = 5
S_CSI_IGNORE = 6
S_DCS_ENTRY = 7
S_DCS_PARAM = 8
S_DCS_INTER = 9
S_DCS_PASS = 10
S_DCS_IGNORE = 11
S_OSC = 12
S_SOS = 13

MAX_PARAMS = 32
MAX_OSC_PARAMS = 16

def color_code(c: int) -> int:
    """A color as the 25 bits a packed style keeps it in.

    c: patty's color (-1 the default, 0-255 the palette, a true color).
    returns: 0 for the default, 1-256 the palette, the true color itself.
    """
    if c < 0:
        return 0
    if c < 256:
        return c + 1
    return c

def code_color(v: int) -> int:
    """The color a packed style's 25 bits hold.

    v: the bits.
    returns: patty's color.
    """
    if v == 0:
        return -1
    if v <= 256:
        return v - 1
    return v

def pack(fg: int, bg: int, fl: int) -> int:
    """A cell's style in one int.

    fg: the text's color.
    bg: the background's.
    fl: the flags.
    returns: the packed style.
    """
    return (fl << FL_SHIFT) | (color_code(bg) << BG_SHIFT) | color_code(fg)

def st_fg(st: int) -> int:
    """A packed style's text color.

    st: the style.
    returns: the color.
    """
    return code_color(st & CODE_MASK)

def st_bg(st: int) -> int:
    """A packed style's background.

    st: the style.
    returns: the color.
    """
    return code_color((st >> BG_SHIFT) & CODE_MASK)

def st_fl(st: int) -> int:
    """A packed style's flags.

    st: the style.
    returns: the flags.
    """
    return st >> FL_SHIFT

def cell_empty(cp: int, st: int) -> bool:
    """Whether a cell is empty (a blank without colors or the marks that
    show; alacritty's Cell::is_empty).

    cp: its character.
    st: its style.
    returns: whether it is.
    """
    return (cp == 32 or cp == 9) and (st & COLORS_MASK) == 0 and (st_fl(st) & F_NOT_EMPTY) == 0

class VtCursor:
    """Where the next character goes, and how it looks.

    line: its screen line.
    col: its column.
    wrap: the last column was written: the next character wraps first.
    fg: the text color characters get.
    bg: the background they get (and erased cells).
    fl: the attributes they get.
    cs0: the charset of G0 (0 ASCII, 1 DEC line drawing).
    cs1: G1's.
    cs2: G2's.
    cs3: G3's.
    """
    line: int = 0
    col: int = 0
    wrap: bool = false
    fg: int = -1
    bg: int = -1
    fl: int = 0
    cs0: int = 0
    cs1: int = 0
    cs2: int = 0
    cs3: int = 0

    def copy(self) -> VtCursor:
        """A copy.

        returns: it.
        """
        return VtCursor(
            self.line,
            self.col,
            self.wrap,
            self.fg,
            self.bg,
            self.fl,
            self.cs0,
            self.cs1,
            self.cs2,
            self.cs3,
        )

    def charset(self, g: int) -> int:
        """The charset of a G set.

        g: 0 to 3.
        returns: 0 ASCII, 1 line drawing.
        """
        if g == 0:
            return self.cs0
        if g == 1:
            return self.cs1
        if g == 2:
            return self.cs2
        return self.cs3

    def set_charset(var self, g: int, cs: int):
        """Set the charset of a G set.

        g: 0 to 3.
        cs: 0 ASCII, 1 line drawing.
        """
        if g == 0:
            self.cs0 = cs
        elif g == 1:
            self.cs1 = cs
        elif g == 2:
            self.cs2 = cs
        else:
            self.cs3 = cs

def __row(cols: int, st: int) -> list[int]:
    """A row's list of one value.

    cols: its length.
    st: the value.
    returns: the list.
    """
    var r: list[int] = []
    r.reserve(cols)
    for i in range(cols):
        r.append(st)
    return r

class VtGrid:
    """A screen and its history: rows of cells, the oldest first, each a
    character (`cp`: a code point, or -(i + 1) for the i-th entry of the
    emulator's table of characters with zero-width marks) and a packed
    style (`st`).

    cp: the rows' characters, a ring: the oldest line at `top`, the
        others after it (wrapping around), spare rows after the `n` live
        ones.
    st: the rows' styles, in the same places.
    top: where the oldest line is.
    n: the live lines (the history's and the screen's).
    rows: the screen's lines.
    cols: its columns.
    max_hist: the most lines the history keeps.
    cur: the cursor.
    saved: the saved cursor (DECSC).
    offset: the lines the view is scrolled back into the history.
    """
    cp: list[list[int]]
    st: list[list[int]]
    top: int
    n: int
    rows: int
    cols: int
    max_hist: int
    cur: VtCursor
    saved: VtCursor
    offset: int = 0

    def hist(self) -> int:
        """The lines of history.

        returns: their count.
        """
        return self.n - self.rows

    def idx(self, line: int) -> int:
        """Where a line is in the lists.

        line: the line (0 the screen's first, negative the history's).
        returns: its index.
        """
        var k = self.top + self.n - self.rows + line
        var cap = len(self.cp)
        if k >= cap:
            k -= cap
        return k

    def __add_bottom(var self):
        """One more line at the bottom, blank (a spare row reused)."""
        var cap = len(self.cp)
        if self.n < cap:
            self.n += 1
            self.reset_line(self.rows - 1, -1)
            return
        if self.top == 0:
            self.cp.append(__row(self.cols, 32))
            self.st.append(__row(self.cols, 0))
        else:
            self.cp.insert(self.top, __row(self.cols, 32))
            self.st.insert(self.top, __row(self.cols, 0))
            self.top += 1
        self.n += 1

    def __drop_oldest(var self):
        """The oldest line goes (its row becomes a spare)."""
        self.top += 1
        if self.top >= len(self.cp):
            self.top = 0
        self.n -= 1

    def __rezero(var self):
        """Put the oldest line first in the lists (three reversals, the
        rows moved, not copied), the spare rows dropped."""
        var cap = len(self.cp)
        if self.top != 0:
            __reverse(self.cp, 0, self.top)
            __reverse(self.cp, self.top, cap)
            __reverse(self.cp, 0, cap)
            __reverse(self.st, 0, self.top)
            __reverse(self.st, self.top, cap)
            __reverse(self.st, 0, cap)
            self.top = 0
        while len(self.cp) > self.n:
            self.cp.pop()
            self.st.pop()

    def reset_line(var self, line: int, bg: int):
        """Blank a line, its background `bg`.

        line: the line.
        bg: the background.
        """
        var i = self.idx(line)
        var s = color_code(bg) << BG_SHIFT
        if len(self.cp[i]) != self.cols:
            self.cp[i] = __row(self.cols, 32)
            self.st[i] = __row(self.cols, s)
            return
        for c in range(self.cols):
            self.cp[i][c] = 32
            self.st[i][c] = s

    def swap(var self, a: int, b: int):
        """Exchange two lines.

        a: a line.
        b: another.
        """
        var i = self.idx(a)
        var j = self.idx(b)
        self.cp.swap(i, j)
        self.st.swap(i, j)

    def put_ascii(var self, data: list[uint8], i: int, k: int, st: int) -> int:
        """Write printable ASCII bytes at the cursor, on its line, as
        `input` does (the fast path of `Vt.feed`): it stops before a cell
        holding part of a wide character (the general path clears it).

        data: the bytes.
        i: the first.
        k: how many (they fit before the line's end).
        st: their packed style.
        returns: how many were written.
        """
        var row = self.idx(self.cur.line)
        var col = self.cur.col
        var t = 0
        while t < k:
            var c = col + t
            if ((self.st[row][c] >> FL_SHIFT) & (F_WIDE | F_SPACER)) != 0:
                break
            self.cp[row][c] = int(data[i + t])
            self.st[row][c] = st
            t += 1
        if t > 0:
            var last = col + t - 1
            if last + 1 < self.cols:
                self.cur.col = last + 1
            else:
                self.cur.col = last
                self.cur.wrap = true
        return t

    def scroll_up(var self, start: int, end: int, n: int, bg: int):
        """Move a region's lines up: its top lines go to the history when
        the region starts at the screen's top, else they are lost; blank
        lines come in at its bottom (alacritty's Grid::scroll_up).

        start: the region's first line.
        end: the line after its last.
        n: how many lines.
        bg: the new lines' background.
        """
        if end - start <= n and start != 0:
            for y in range(start, end):
                self.reset_line(y, bg)
            return
        if self.offset != 0:
            self.offset = min(self.offset + n, self.max_hist)
        if start == 0:
            for k in range(n):
                if self.hist() >= self.max_hist:
                    self.__drop_oldest()
                self.__add_bottom()
            var i = self.rows - 1
            while i >= end:
                self.swap(i, i - n)
                i -= 1
        else:
            for i in range(start, end - n):
                self.swap(i, i + n)
        for y in range(end - n, end):
            self.reset_line(y, bg)

    def scroll_down(var self, start: int, end: int, n: int, bg: int):
        """Move a region's lines down; blank lines come in at its top
        (alacritty's Grid::scroll_down).

        start: the region's first line.
        end: the line after its last.
        n: how many lines.
        bg: the new lines' background.
        """
        if end - start <= n:
            for y in range(start, end):
                self.reset_line(y, bg)
            return
        var line = end - 1
        while line >= start + n:
            self.swap(line, line - n)
            line -= 1
        for y in range(start, start + n):
            self.reset_line(y, bg)

    def clear_viewport(var self, bg: int):
        """Clear the screen by scrolling its content into the history, up
        to its last line that is not empty (alacritty's clear_viewport).

        bg: the cleared lines' background.
        """
        var positions = 1
        var found = false
        var y = self.rows - 1
        while y >= 0 and not found:
            var i = self.idx(y)
            var c = self.cols - 1
            while c >= 0:
                if not cell_empty(self.cp[i][c], self.st[i][c]):
                    found = true
                    positions = y + 1
                    break
                c -= 1
            y -= 1
        if not found and self.hist() > 0:
            positions = 0
        self.scroll_up(0, self.rows, positions, bg)
        for line in range(0, self.rows - positions):
            self.reset_line(line, bg)

    def clear_history(var self):
        """Drop the history."""
        var h = self.hist()
        for k in range(h):
            self.__drop_oldest()
        if len(self.cp) > self.n + 1000:
            self.__rezero()
        self.offset = 0

    def reset(var self):
        """Back to an empty screen: no history, the cursors at home."""
        self.clear_history()
        self.saved = VtCursor()
        self.cur = VtCursor()
        self.offset = 0
        for y in range(self.rows):
            self.reset_line(y, -1)

    # ---- resizing (alacritty's grid/resize.rs) ---------------------------

    def resize(var self, reflow: bool, rows: int, cols: int):
        """A new size: lines added from the history or blank at the
        bottom, removed to the history above the cursor; columns
        reflowed (`reflow`) or cut.

        reflow: join and split the lines that wrapped.
        rows: the lines.
        cols: the columns.
        """
        if self.rows < rows:
            self.__grow_lines(rows)
        elif self.rows > rows:
            self.__shrink_lines(rows)
        if self.cols < cols:
            self.__grow_columns(reflow, cols)
        elif self.cols > cols:
            self.__shrink_columns(reflow, cols)

    def __grow_lines(var self, target: int):
        """More lines: the history's last lines come back on the screen,
        blank lines below once it is empty.

        target: the lines.
        """
        var added = target - self.rows
        var hist = self.hist()
        var from_hist = min(hist, added)
        self.rows = target
        if from_hist != added:
            var more = added - from_hist
            if self.offset != 0:
                self.offset = min(self.offset + more, self.max_hist)
            for k in range(more):
                self.__add_bottom()
        self.saved.line += from_hist
        self.cur.line += from_hist
        self.offset = max(self.offset - added, 0)
        self.offset = min(self.offset, self.hist())

    def __shrink_lines(var self, target: int):
        """Fewer lines: the lines above the cursor go to the history as
        needed to keep it on the screen, the lines below are dropped.

        target: the lines.
        """
        var required = max(self.cur.line + 1 - target, 0)
        if required > 0:
            self.scroll_up(0, self.rows, required, -1)
            self.cur.line = min(self.cur.line, target - 1)
        self.saved.line = min(self.saved.line, target - 1)
        self.n -= self.rows - target
        self.rows = target

    def __live(var self) -> tuple[list[list[int]], list[list[int]]]:
        """Take the live rows out (the oldest first).

        returns: their characters and styles.
        """
        self.__rezero()
        var cp: list[list[int]] = []
        var st: list[list[int]] = []
        cp, self.cp = self.cp, cp
        st, self.st = self.st, st
        self.n = 0
        self.top = 0
        return (cp, st)

    def __cursor_sub(self, line: int, col: int, n: int) -> list[int]:
        """A point `n` cells before another (Point::sub, clamped to the
        screen).

        line: the point's line.
        col: its column.
        n: the cells.
        returns: [line, col].
        """
        var cols = self.cols
        var changes = max(n + cols - 1 - col, 0) / cols
        var l = line - changes
        var c = (cols + col - n % cols) % cols
        c = min(c, cols - 1)
        if l < 0:
            return [0, 0]
        if l > self.rows - 1:
            return [self.rows - 1, cols - 1]
        return [l, c]

    def __grow_columns(var self, reflow: bool, columns: int):
        """More columns: a wrapped line pulls back the cells of the next.

        reflow: join the lines that wrapped.
        columns: the columns.
        """
        self.cols = columns
        var rows_cp, rows_st = self.__live()
        var out_cp: list[list[int]] = []
        var out_st: list[list[int]] = []
        var line_delta_sum = 0
        if self.cur.wrap and reflow:
            self.cur.wrap = false
            self.cur.col += 1
        var n = len(rows_cp)
        var spacer = F_LEAD << FL_SHIFT
        for k in range(n):
            var i = n - 1 - k
            var rcp = rows_cp[k].clone()
            var rst = rows_st[k].clone()
            var m = len(out_cp)
            var should = false
            if m > 0 and reflow:
                var ll = len(out_cp[m - 1])
                should = ll > 0 and ll < columns and (st_fl(out_st[m - 1][ll - 1]) & F_WRAP) != 0
            if not should:
                out_cp.append(move rcp)
                out_st.append(move rst)
                continue
            var ll = len(out_cp[m - 1])
            out_st[m - 1][ll - 1] = out_st[m - 1][ll - 1] & (-1 - (F_WRAP << FL_SHIFT))
            var last_len = ll
            if last_len >= 1 and (st_fl(out_st[m - 1][last_len - 1]) & F_LEAD) != 0:
                out_cp[m - 1].pop()
                out_st[m - 1].pop()
                last_len -= 1
            var num_wrapped = columns - last_len
            var take = min(len(rcp), num_wrapped)
            var cut = take
            var add_spacer = false
            if take > 0 and (st_fl(rst[take - 1]) & F_WIDE) != 0:
                num_wrapped -= 1
                cut = take - 1
                add_spacer = true
            for c in range(cut):
                out_cp[m - 1].append(rcp[c])
                out_st[m - 1].append(rst[c])
            if add_spacer:
                out_cp[m - 1].append(32)
                out_st[m - 1].append(spacer)
            rcp = rcp[cut:]
            rst = rst[cut:]
            var clear = __row_clear(rcp, rst)
            var cbl = self.rows - self.cur.line - 1
            if i == cbl and reflow:
                var t = self.__cursor_sub(self.cur.line, self.cur.col, num_wrapped)
                if t[1] == 0 and clear:
                    self.cur.wrap = true
                    t = self.__cursor_sub(t[0], t[1], 1)
                self.cur.col = t[1]
                var ld = self.cur.line - t[0]
                if ld != 0 and clear:
                    continue
                line_delta_sum += ld
            elif clear:
                if i < self.offset:
                    self.offset = max(self.offset - 1, 0)
                if i < cbl:
                    self.cur.line += 1
                continue
            var ll2 = len(out_st[m - 1])
            if ll2 > 0:
                out_st[m - 1][ll2 - 1] = out_st[m - 1][ll2 - 1] | (F_WRAP << FL_SHIFT)
            out_cp.append(move rcp)
            out_st.append(move rst)
        if len(out_cp) < self.rows:
            var d = self.rows - len(out_cp)
            self.cur.line = max(self.cur.line - d, 0)
            while len(out_cp) < self.rows:
                out_cp.append(__row(columns, 32))
                out_st.append(__row(columns, 0))
        if line_delta_sum != 0:
            var cbl = self.rows - self.cur.line - 1
            var available = min(cbl, len(out_cp) - self.rows)
            var overflow = max(line_delta_sum - available, 0)
            var keep = len(out_cp) + overflow - line_delta_sum
            while len(out_cp) > keep:
                out_cp.pop()
                out_st.pop()
            self.cur.line = max(self.cur.line - overflow, 0)
        for k in range(len(out_cp)):
            while len(out_cp[k]) < columns:
                out_cp[k].append(32)
                out_st[k].append(0)
        self.n = len(out_cp)
        self.cp = move out_cp
        self.st = move out_st
        self.top = 0
        self.offset = min(self.offset, self.hist())

    def __shrink_columns(var self, reflow: bool, columns: int):
        """Fewer columns: a line's cells beyond them wrap to a new line
        (or join the next when it continued this one).

        reflow: split the lines.
        columns: the columns.
        """
        self.cols = columns
        if self.cur.wrap and reflow:
            self.cur.wrap = false
            self.cur.col += 1
        var rows_cp, rows_st = self.__live()
        var out_cp: list[list[int]] = []
        var out_st: list[list[int]] = []
        var buf_cp: list[int] = []
        var buf_st: list[int] = []
        var buffered = false
        var n = len(rows_cp)
        var spacer = F_LEAD << FL_SHIFT
        for k in range(n):
            var i = n - 1 - k
            var rcp = rows_cp[k].clone()
            var rst = rows_st[k].clone()
            if buffered:
                var cbl = self.rows - self.cur.line - 1
                if i == cbl:
                    self.cur.col += len(buf_cp)
                var ncp = buf_cp.clone()
                var nst = buf_st.clone()
                ncp.extend(move rcp)
                nst.extend(move rst)
                rcp = move ncp
                rst = move nst
                buffered = false
            while true:
                # the cells beyond the width, trailing empty ones dropped
                var wcp: list[int] = []
                var wst: list[int] = []
                var has_wrapped = false
                if len(rcp) > columns:
                    wcp = rcp[columns:]
                    wst = rst[columns:]
                    while len(rcp) > columns:
                        rcp.pop()
                        rst.pop()
                    var keep = len(wcp)
                    while keep > 0 and cell_empty(wcp[keep - 1], wst[keep - 1]):
                        keep -= 1
                    while len(wcp) > keep:
                        wcp.pop()
                        wst.pop()
                    has_wrapped = len(wcp) > 0
                if not has_wrapped or not reflow:
                    var cbl = self.rows - self.cur.line - 1
                    if reflow and i == cbl and self.cur.col > columns:
                        wcp = []
                        wst = []
                    else:
                        out_cp.append(move rcp)
                        out_st.append(move rst)
                        break
                if len(rcp) >= columns and (st_fl(rst[columns - 1]) & F_WIDE) != 0:
                    wcp.insert(0, rcp[columns - 1])
                    wst.insert(0, rst[columns - 1])
                    rcp[columns - 1] = 32
                    rst[columns - 1] = spacer
                var wl = len(wcp)
                if wl > 0 and (st_fl(wst[wl - 1]) & F_LEAD) != 0:
                    if wl == 1:
                        rst[columns - 1] = rst[columns - 1] | (F_WRAP << FL_SHIFT)
                        out_cp.append(move rcp)
                        out_st.append(move rst)
                        break
                    wst[wl - 2] = wst[wl - 2] | (F_WRAP << FL_SHIFT)
                    wcp.pop()
                    wst.pop()
                    wl -= 1
                var rl = len(rst)
                if rl > 0:
                    rst[rl - 1] = rst[rl - 1] | (F_WRAP << FL_SHIFT)
                out_cp.append(move rcp)
                out_st.append(move rst)
                if wl > 0 and (st_fl(wst[wl - 1]) & F_WRAP) != 0 and i >= 1 and wl < columns:
                    wst[wl - 1] = wst[wl - 1] & (-1 - (F_WRAP << FL_SHIFT))
                    buf_cp = move wcp
                    buf_st = move wst
                    buffered = true
                    break
                var cbl = self.rows - self.cur.line - 1
                if (i == cbl and self.cur.col < columns) or i < cbl:
                    self.cur.line = max(self.cur.line - 1, 0)
                if i == cbl and self.cur.col >= columns:
                    self.cur.col -= columns
                while len(wcp) < columns:
                    wcp.append(32)
                    wst.append(0)
                rcp = move wcp
                rst = move wst
                if i < self.offset:
                    self.offset += 1
        var limit = self.max_hist + self.rows
        if len(out_cp) > limit:
            out_cp = out_cp[len(out_cp) - limit:]
            out_st = out_st[len(out_st) - limit:]
        self.n = len(out_cp)
        self.cp = move out_cp
        self.st = move out_st
        self.top = 0
        self.offset = min(self.offset, self.hist())
        if not reflow:
            self.cur.col = min(self.cur.col, columns - 1)
        elif self.cur.col == columns and (st_fl(self.st[self.idx(self.cur.line)][columns - 1]) & F_WRAP) == 0:
            self.cur.wrap = true
            self.cur.col -= 1
        else:
            if self.cur.line < 0:
                self.cur.line = 0
                self.cur.col = 0
            elif self.cur.line > self.rows - 1:
                self.cur.line = self.rows - 1
                self.cur.col = columns - 1
            else:
                self.cur.col = min(self.cur.col, columns - 1)
        self.saved.col = min(self.saved.col, columns - 1)

def __reverse(xs: var list[list[int]], a: int, b: int):
    """Reverse a part of a list in place.

    xs: the list.
    a: the part's first index.
    b: the index after its last.
    """
    var i = a
    var j = b - 1
    while i < j:
        xs.swap(i, j)
        i += 1
        j -= 1

def new_grid(rows: int, cols: int, max_hist: int) -> VtGrid:
    """An empty screen.

    rows: its lines.
    cols: its columns.
    max_hist: the lines its history keeps.
    returns: the grid.
    """
    var cp: list[list[int]] = []
    var st: list[list[int]] = []
    for y in range(rows):
        cp.append(__row(cols, 32))
        st.append(__row(cols, 0))
    return VtGrid(move cp, move st, 0, rows, rows, cols, max_hist, VtCursor(), VtCursor())

class Vt:
    """A terminal: what a program wrote, as cells (see the module's
    docstring).

    screens: the screen shown (the primary or the alternate one), then
        the other.
    tabs: the tab stops, a flag per column.
    titles: the titles pushed (CSI 22 t).
    kb: the kitty keyboard modes pushed on this screen.
    kb_other: those of the other screen.
    colors: the palette entries the program set (OSC 4, 10, 11).
    theme: the colors a query is answered with: the default text, the
        default background, the 16 palette entries (empty: a dark theme).
    replies: what the program asked for (reports), to write back to it.
    clipboard: the texts the program copied (OSC 52).
    marks: the characters with zero-width marks (cells point to them).
    mode: the modes (the M_ bits).
    region_top: the scroll region's first line.
    region_end: the line after its last.
    charset: the active G set (SO and SI switch it).
    title: the window title the program set, as shown (a reset leaves
        it).
    own_title: the terminal's title, which CSI 22 t pushes ("" after a
        reset).
    bell: the program rang the bell.
    sel_ty: the selection's kind: 0 none, 1 simple, 2 words, 3 lines.
    sel_sl: its start's line.
    sel_sc: its start's column.
    sel_ss: its start's side (0 left, 1 right).
    sel_el: its end's line.
    sel_ec: its end's column.
    sel_es: its end's side.
    anchor_l: where a drag started (line).
    anchor_c: where a drag started (column).
    anchor_ok: a drag started.
    state: the parser's state (S_).
    params: a sequence's parameters, subparameters included.
    subs: at each parameter's start, how many values it has.
    nparams: the values collected.
    cur_sub: the subparameters of the parameter being read.
    param: the value being read.
    inter: the intermediate bytes.
    ignoring: too many parameters or intermediates: no dispatch.
    osc: an OSC string's bytes, without the `;` between parameters.
    osc_ends: where its parameters end in `osc`.
    u_need: the continuation bytes a UTF-8 character still needs.
    u_cp: the code point read so far.
    u_lo: the lowest byte the next continuation may be.
    u_hi: the highest.
    preceding: the last character printed (REP repeats it), -1 none.
    stopped: a synchronized update just started: the rest of the bytes
        are held.
    sync_on: a synchronized update is held.
    sync_until: when it is applied anyway.
    sync_buf: its bytes.
    """
    screens: list[VtGrid]
    tabs: list[bool]
    titles: list[str]
    kb: list[int]
    kb_other: list[int]
    colors: dict[int, int]
    theme: list[int]
    replies: list[str]
    clipboard: list[str]
    marks: list[str]
    mode: int = M_DEFAULT
    region_top: int = 0
    region_end: int = 0
    charset: int = 0
    title: str = ""
    own_title: str = ""
    bell: bool = false
    sel_ty: int = 0
    sel_sl: int = 0
    sel_sc: int = 0
    sel_ss: int = 0
    sel_el: int = 0
    sel_ec: int = 0
    sel_es: int = 0
    anchor_l: int = 0
    anchor_c: int = 0
    anchor_ok: bool = false
    private state: int = 0
    private params: list[int] = []
    private subs: list[int] = []
    private nparams: int = 0
    private cur_sub: int = 0
    private param: int = 0
    private inter: list[int] = []
    private ignoring: bool = false
    private osc: list[uint8] = []
    private osc_ends: list[int] = []
    private u_need: int = 0
    private u_cp: int = 0
    private u_lo: int = 128
    private u_hi: int = 191
    private preceding: int = -1
    private stopped: bool = false
    private sync_on: bool = false
    private sync_until: float = 0.0
    private sync_buf: list[uint8] = []
    # the parser

    def init_parser(var self):
        """Room for the parser's parameters (called once, by new_vt)."""
        for k in range(MAX_PARAMS):
            self.params.append(0)
            self.subs.append(0)

    # ---- sizes and lines ------------------------------------------------

    def rows(self) -> int:
        """The screen's lines.

        returns: their count.
        """
        return self.screens[0].rows

    def cols(self) -> int:
        """The screen's columns.

        returns: their count.
        """
        return self.screens[0].cols

    def history_size(self) -> int:
        """The lines of history above the screen.

        returns: their count.
        """
        return self.screens[0].hist()

    def __cell_cp(self, line: int, col: int) -> int:
        """A cell's character.

        line: its line.
        col: its column.
        returns: the code point (negative: with marks).
        """
        return self.screens[0].cp[self.screens[0].idx(line)][col]

    def __cell_st(self, line: int, col: int) -> int:
        """A cell's packed style.

        line: its line.
        col: its column.
        returns: the style.
        """
        return self.screens[0].st[self.screens[0].idx(line)][col]

    def __set_cell(var self, line: int, col: int, cp: int, st: int):
        """Set a cell.

        line: its line.
        col: its column.
        cp: its character.
        st: its style.
        """
        var i = self.screens[0].idx(line)
        self.screens[0].cp[i][col] = cp
        self.screens[0].st[i][col] = st

    def __add_flags(var self, line: int, col: int, f: int):
        """Set flags on a cell.

        line: its line.
        col: its column.
        f: the flags.
        """
        var i = self.screens[0].idx(line)
        self.screens[0].st[i][col] = self.screens[0].st[i][col] | (f << FL_SHIFT)

    def __remove_flags(var self, line: int, col: int, f: int):
        """Clear flags of a cell.

        line: its line.
        col: its column.
        f: the flags.
        """
        var i = self.screens[0].idx(line)
        self.screens[0].st[i][col] = self.screens[0].st[i][col] & ~(f << FL_SHIFT)

    def __base(self, cp: int) -> int:
        """A cell's character without its marks.

        cp: the cell's code point.
        returns: the base character.
        """
        if cp >= 0:
            return cp
        return int(self.marks[-cp - 1][0])

    def __text(self, cp: int) -> str:
        """A cell's text, its marks included.

        cp: the cell's code point.
        returns: the text.
        """
        if cp >= 0:
            return str(char(cp))
        return self.marks[-cp - 1]

    def __blank(self) -> int:
        """The style erased cells get: the cursor's background.

        returns: the packed style.
        """
        return color_code(self.screens[0].cur.bg) << BG_SHIFT

    def __reply(var self, s: str):
        """Queue a report for the program.

        s: the bytes.
        """
        self.replies.append(s)

    def take_replies(var self) -> str:
        """The reports the program asked for since the last call.

        returns: their bytes, joined ("" for none).
        """
        if len(self.replies) == 0:
            return ""
        var s = "".join(self.replies)
        self.replies.clear()
        return s

    def take_clipboard(var self) -> str:
        """The text the program last copied (OSC 52) since the last call.

        returns: it ("" for none).
        """
        if len(self.clipboard) == 0:
            return ""
        var s = self.clipboard[len(self.clipboard) - 1]
        self.clipboard.clear()
        return s

    def set_theme(var self, colors: list[int]):
        """The colors a color query is answered with.

        colors: the default text, the default background, the 16 palette
            entries, as 0xRRGGBB (another count: a dark theme's).
        """
        if len(colors) == 18:
            self.theme = colors.clone()
        else:
            self.theme = []

    # ---- the handler: what each sequence does (alacritty's Term) -------

    def __wrapline(var self):
        """Go to the next line's start, marking the line as wrapped."""
        if (self.mode & M_LINE_WRAP) == 0:
            return
        self.__add_flags(self.screens[0].cur.line, self.screens[0].cur.col, F_WRAP)
        if self.screens[0].cur.line + 1 >= self.region_end:
            self.linefeed()
        else:
            self.screens[0].cur.line += 1
        self.screens[0].cur.col = 0
        self.screens[0].cur.wrap = false

    def __map_charset(self, c: int) -> int:
        """A character through the active charset (DEC line drawing maps
        ASCII letters to box parts).

        c: the code point.
        returns: the one shown.
        """
        if self.screens[0].cur.charset(self.charset) == 0 or c < 95 or c > 126:
            return c
        if c == 95:
            return 32
        var table = "◆▒␉␌␍␊°±␤␋┘┐┌└┼⎺⎻─⎼⎽├┤┴┬│≤≥π≠£·"
        return int(table[c - 96])

    def __write_at_cursor(var self, c: int, extra: int):
        """Write a character in the cursor's cell with the cursor's style,
        clearing the wide character it overwrites.

        c: the code point.
        extra: flags added (wide, spacer, leading spacer).
        """
        var ch = self.__map_charset(c)
        var line = self.screens[0].cur.line
        var col = self.screens[0].cur.col
        var fl = st_fl(self.__cell_st(line, col))
        if (fl & (F_WIDE | F_SPACER)) != 0:
            var last = self.screens[0].cols - 1
            if (fl & F_WIDE) != 0 and col < last:
                self.__remove_flags(line, col + 1, F_SPACER)
            elif col > 0:
                # the wide character before loses its width and marks
                self.__remove_flags(line, col - 1, F_WIDE)
                var pst = self.__cell_st(line, col - 1)
                self.__set_cell(line, col - 1, 32, pst)
            if col <= 1 and line != -self.screens[0].hist():
                self.__remove_flags(line - 1, last, F_LEAD)
        self.__set_cell(
            line,
            col,
            ch,
            pack(self.screens[0].cur.fg, self.screens[0].cur.bg, self.screens[0].cur.fl | extra),
        )

    def input(var self, c: int):
        """Print a character.

        c: its code point.
        """
        if c == 127:
            return
        var width = char_width(c)
        if width == 0:
            # a mark joins the character before it
            var col = self.screens[0].cur.col
            if not self.screens[0].cur.wrap and col > 0:
                col -= 1
            var line = self.screens[0].cur.line
            if (st_fl(self.__cell_st(line, col)) & F_SPACER) != 0 and col > 0:
                col -= 1
            var old = self.__cell_cp(line, col)
            self.marks.append(self.__text(old) + str(char(c)))
            self.screens[0].cp[self.screens[0].idx(line)][col] = -len(self.marks)
            return
        if self.screens[0].cur.wrap:
            self.__wrapline()
        var cols = self.screens[0].cols
        if (self.mode & M_INSERT) != 0 and self.screens[0].cur.col + width < cols:
            var i = self.screens[0].idx(self.screens[0].cur.line)
            var k = cols - width - 1
            while k >= self.screens[0].cur.col:
                self.screens[0].cp[i].swap(k + width, k)
                self.screens[0].st[i].swap(k + width, k)
                k -= 1
        if width == 1:
            self.__write_at_cursor(c, 0)
        else:
            if self.screens[0].cur.col + 1 >= cols:
                if (self.mode & M_LINE_WRAP) != 0:
                    self.__write_at_cursor(32, F_LEAD)
                    self.__wrapline()
                else:
                    self.screens[0].cur.wrap = true
                    return
            self.__write_at_cursor(c, F_WIDE)
            self.screens[0].cur.col += 1
            self.__write_at_cursor(32, F_SPACER)
        if self.screens[0].cur.col + 1 < cols:
            self.screens[0].cur.col += 1
        else:
            self.screens[0].cur.wrap = true

    def __goto(var self, line: int, col: int):
        """Move the cursor (within the scroll region in origin mode).

        line: the line.
        col: the column.
        """
        var y_off = 0
        var max_y = self.screens[0].rows - 1
        if (self.mode & M_ORIGIN) != 0:
            y_off = self.region_top
            max_y = self.region_end - 1
        self.screens[0].cur.line = max(min(line + y_off, max_y), 0)
        self.screens[0].cur.col = min(max(col, 0), self.screens[0].cols - 1)
        self.screens[0].cur.wrap = false

    def linefeed(var self):
        """LF: the next line, scrolling at the region's bottom."""
        var nxt = self.screens[0].cur.line + 1
        if nxt == self.region_end:
            self.__scroll_up(1)
        elif nxt < self.screens[0].rows:
            self.screens[0].cur.line += 1

    def __carriage_return(var self):
        """CR."""
        self.screens[0].cur.col = 0
        self.screens[0].cur.wrap = false

    def __put_tab(var self, count: int):
        """HT: to the next tab stop (a tab cell marks where it started).

        count: how many stops.
        """
        if self.screens[0].cur.wrap:
            self.__wrapline()
            return
        var n = count
        while self.screens[0].cur.col < self.screens[0].cols and n != 0:
            n -= 1
            var i = self.screens[0].idx(self.screens[0].cur.line)
            if self.screens[0].cp[i][self.screens[0].cur.col] == 32:
                self.screens[0].cp[i][self.screens[0].cur.col] = self.__map_charset(9)
            while true:
                if self.screens[0].cur.col + 1 == self.screens[0].cols:
                    break
                self.screens[0].cur.col += 1
                if self.tabs[self.screens[0].cur.col]:
                    break

    def __backspace(var self):
        """BS."""
        if self.screens[0].cur.col > 0:
            self.screens[0].cur.col -= 1
            self.screens[0].cur.wrap = false

    def __rotate_selection(var self, start: int, end: int, delta: int):
        """Move the selection with the lines of a region that scrolled
        (alacritty's Selection::rotate).

        start: the region's first line.
        end: the line after its last.
        delta: the lines it moved up (negative: down).
        """
        if self.sel_ty == 0:
            return
        var sl = self.sel_sl
        var sc = self.sel_sc
        var ss = self.sel_ss
        var el = self.sel_el
        var ec = self.sel_ec
        var es = self.sel_es
        var swapped = sl > el or (sl == el and sc > ec)
        if swapped:
            sl = self.sel_el
            sc = self.sel_ec
            ss = self.sel_es
            el = self.sel_sl
            ec = self.sel_sc
            es = self.sel_ss
        var bottom = self.screens[0].rows - 1
        if (sl >= start or start == 0) and sl < end:
            sl = min(sl - delta, bottom)
            if sl >= end and el < end:
                self.sel_ty = 0
                return
            if sl < start and start != 0:
                sc = 0
                ss = 0
                sl = start
        if (el >= start or start == 0) and el < end:
            el = min(el - delta, bottom)
            if el < sl:
                self.sel_ty = 0
                return
            if el >= end:
                ec = self.screens[0].cols - 1
                es = 1
                el = end - 1
        if swapped:
            self.sel_sl = el
            self.sel_sc = ec
            self.sel_ss = es
            self.sel_el = sl
            self.sel_ec = sc
            self.sel_es = ss
        else:
            self.sel_sl = sl
            self.sel_sc = sc
            self.sel_ss = ss
            self.sel_el = el
            self.sel_ec = ec
            self.sel_es = es

    def __scroll_up_from(var self, origin: int, n: int):
        """Scroll the lines from `origin` to the region's bottom up.

        origin: the first line that moves.
        n: how many lines.
        """
        var lines = min(n, self.region_end - self.region_top)
        self.__rotate_selection(origin, self.region_end, lines)
        self.screens[0].scroll_up(origin, self.region_end, lines, self.screens[0].cur.bg)

    def __scroll_down_from(var self, origin: int, n: int):
        """Scroll the lines from `origin` to the region's bottom down.

        origin: the first line that moves.
        n: how many lines.
        """
        var lines = min(n, self.region_end - self.region_top)
        lines = min(lines, self.region_end - origin)
        self.__rotate_selection(origin, self.region_end, -lines)
        self.screens[0].scroll_down(origin, self.region_end, lines, self.screens[0].cur.bg)

    def __scroll_up(var self, n: int):
        """SU: the region's lines up.

        n: how many.
        """
        self.__scroll_up_from(self.region_top, n)

    def __scroll_down(var self, n: int):
        """SD: the region's lines down.

        n: how many.
        """
        self.__scroll_down_from(self.region_top, n)

    def __reverse_index(var self):
        """RI: the line above, scrolling down at the region's top."""
        if self.screens[0].cur.line == self.region_top:
            self.__scroll_down(1)
        else:
            self.screens[0].cur.line = max(self.screens[0].cur.line - 1, 0)

    def __insert_blank(var self, count: int):
        """ICH: blanks at the cursor, the rest of the line pushed right.

        count: how many.
        """
        var cols = self.screens[0].cols
        var n = min(count, cols - self.screens[0].cur.col)
        var src = self.screens[0].cur.col
        var dst = src + n
        var cells = cols - dst
        var i = self.screens[0].idx(self.screens[0].cur.line)
        var k = cells - 1
        while k >= 0:
            self.screens[0].cp[i].swap(dst + k, src + k)
            self.screens[0].st[i].swap(dst + k, src + k)
            k -= 1
        var b = self.__blank()
        for c in range(src, dst):
            self.screens[0].cp[i][c] = 32
            self.screens[0].st[i][c] = b

    def __delete_chars(var self, count: int):
        """DCH: cells removed at the cursor, the rest pulled left.

        count: how many.
        """
        var cols = self.screens[0].cols
        var n = min(count, cols)
        var start = self.screens[0].cur.col
        var end = min(start + n, cols - 1)
        var cells = cols - end
        var i = self.screens[0].idx(self.screens[0].cur.line)
        for k in range(cells):
            self.screens[0].cp[i].swap(start + k, end + k)
            self.screens[0].st[i].swap(start + k, end + k)
        var b = self.__blank()
        for c in range(cols - n, cols):
            self.screens[0].cp[i][c] = 32
            self.screens[0].st[i][c] = b

    def __erase_chars(var self, count: int):
        """ECH: cells blanked from the cursor.

        count: how many.
        """
        var start = self.screens[0].cur.col
        var end = min(start + count, self.screens[0].cols)
        var i = self.screens[0].idx(self.screens[0].cur.line)
        var b = self.__blank()
        for c in range(start, end):
            self.screens[0].cp[i][c] = 32
            self.screens[0].st[i][c] = b

    def __insert_lines(var self, n: int):
        """IL: blank lines at the cursor's, those below pushed down.

        n: how many.
        """
        var origin = self.screens[0].cur.line
        if origin >= self.region_top and origin < self.region_end:
            self.__scroll_down_from(origin, n)

    def __delete_lines(var self, n: int):
        """DL: the cursor's line and those below removed, the rest pulled
        up.

        n: how many.
        """
        var origin = self.screens[0].cur.line
        var lines = min(self.screens[0].rows - origin, n)
        if lines > 0 and origin >= self.region_top and origin < self.region_end:
            self.__scroll_up_from(origin, lines)

    def __selection_hits(self, first: int, last: int) -> bool:
        """Whether the selection touches some lines.

        first: the first line.
        last: the last line (included).
        returns: whether it does.
        """
        if self.sel_ty == 0:
            return false
        var a = min(self.sel_sl, self.sel_el)
        var b = max(self.sel_sl, self.sel_el)
        return last >= a and first <= b

    def __clear_line(var self, how: int):
        """EL: 0 from the cursor, 1 up to it, 2 the whole line.

        how: the mode.
        """
        var left = 0
        var right = self.screens[0].cols
        if how == 0:
            if self.screens[0].cur.wrap:
                return
            left = self.screens[0].cur.col
        elif how == 1:
            right = self.screens[0].cur.col + 1
        var i = self.screens[0].idx(self.screens[0].cur.line)
        var b = self.__blank()
        for c in range(left, right):
            self.screens[0].cp[i][c] = 32
            self.screens[0].st[i][c] = b
        if self.__selection_hits(self.screens[0].cur.line, self.screens[0].cur.line):
            self.sel_ty = 0

    def __clear_screen(var self, how: int):
        """ED: 0 below the cursor, 1 above it, 2 all, 3 the history.

        how: the mode.
        """
        var b = self.__blank()
        var bg = self.screens[0].cur.bg
        var line = self.screens[0].cur.line
        if how == 1:
            if line > 1:
                for y in range(0, line):
                    self.screens[0].reset_line(y, bg)
            var end = min(self.screens[0].cur.col + 1, self.screens[0].cols)
            var i = self.screens[0].idx(line)
            for c in range(0, end):
                self.screens[0].cp[i][c] = 32
                self.screens[0].st[i][c] = b
            if self.__selection_hits(0, line):
                self.sel_ty = 0
        elif how == 0:
            var i = self.screens[0].idx(line)
            for c in range(self.screens[0].cur.col, self.screens[0].cols):
                self.screens[0].cp[i][c] = 32
                self.screens[0].st[i][c] = b
            if line < self.screens[0].rows - 1:
                for y in range(line + 1, self.screens[0].rows):
                    self.screens[0].reset_line(y, bg)
            if self.__selection_hits(line, self.screens[0].rows - 1):
                self.sel_ty = 0
        elif how == 2:
            if (self.mode & M_ALT_SCREEN) != 0:
                for y in range(self.screens[0].rows):
                    self.screens[0].reset_line(y, bg)
            else:
                self.screens[0].clear_viewport(bg)
            self.sel_ty = 0
        elif how == 3:
            if self.screens[0].hist() > 0:
                self.screens[0].clear_history()
                if self.sel_ty != 0 and min(self.sel_sl, self.sel_el) < 0:
                    self.sel_ty = 0

    def __set_scroll_region(var self, top: int, bottom: int):
        """DECSTBM: the scroll region, then the cursor home.

        top: its first line (1-based).
        bottom: its last (1-based; 0 the screen's last).
        """
        var b = bottom if bottom > 0 else self.screens[0].rows
        if top >= b:
            return
        self.region_top = min(top - 1, self.screens[0].rows)
        self.region_end = min(b, self.screens[0].rows)
        self.__goto(0, 0)

    def __swap_alt(var self):
        """Switch between the primary and the alternate screen."""
        if (self.mode & M_ALT_SCREEN) == 0:
            self.screens[1].cur = self.screens[0].cur.copy()
            self.screens[0].saved = self.screens[0].cur.copy()
            for y in range(self.screens[1].rows):
                self.screens[1].reset_line(y, self.screens[1].cur.bg)
        var k = self.kb.clone()
        self.kb = self.kb_other.clone()
        self.kb_other = k
        var top_mode = 0
        if len(self.kb) > 0:
            top_mode = self.kb[len(self.kb) - 1]
        self.__set_kb(top_mode, 1)
        self.screens.swap(0, 1)
        self.mode = self.mode ^ M_ALT_SCREEN
        self.sel_ty = 0

    def __set_kb(var self, flags: int, how: int):
        """Set the kitty keyboard flags: 1 replace, 2 union, 3 difference.

        flags: the protocol's flags.
        how: how they combine with the current ones.
        """
        var active = (self.mode & M_KITTY) >> M_KITTY_SHIFT
        var f = flags & 31
        if how == 2:
            f = active | f
        elif how == 3:
            f = active & (31 - f)
        self.mode = (self.mode & (-1 - M_KITTY)) | (f << M_KITTY_SHIFT)

    def __deccolm(var self):
        """DECCOLM's side effects: no region, the screen cleared."""
        self.__set_scroll_region(1, 0)
        for y in range(self.screens[0].rows):
            self.screens[0].reset_line(y, self.screens[0].cur.bg)

    def __reset_state(var self):
        """RIS: the terminal as new (its history dropped)."""
        if (self.mode & M_ALT_SCREEN) != 0:
            self.screens.swap(0, 1)
        self.charset = 0
        self.screens[0].reset()
        self.screens[1].reset()
        self.region_top = 0
        self.region_end = self.screens[0].rows
        self.tabs = __tabs(self.screens[0].cols)
        self.titles.clear()
        self.own_title = ""
        self.sel_ty = 0
        self.kb.clear()
        self.kb_other.clear()
        self.mode = M_DEFAULT

    def __sgr(var self, groups: list[list[int]]):
        """SGR: the attributes and colors of what is printed next.

        groups: the parameters, each with its subparameters.
        """
        if len(groups) == 0:
            self.screens[0].cur.fg = -1
            self.screens[0].cur.bg = -1
            self.screens[0].cur.fl = 0
            return
        var k = 0
        while k < len(groups):
            var p = groups[k]
            k += 1
            var a = p[0]
            if len(p) == 1 or a == 4 or a == 38 or a == 48 or a == 58:
                pass
            else:
                continue
            var fl = self.screens[0].cur.fl
            if a == 0:
                self.screens[0].cur.fg = -1
                self.screens[0].cur.bg = -1
                fl = 0
            elif a == 1:
                fl = fl | F_BOLD
            elif a == 2:
                fl = fl | F_DIM
            elif a == 3:
                fl = fl | F_ITALIC
            elif a == 4:
                if len(p) >= 2 and p[1] == 0:
                    fl = fl & (-1 - F_UNDER)
                else:
                    fl = fl | F_UNDER
            elif a == 7:
                fl = fl | F_INVERSE
            elif a == 8:
                fl = fl | F_HIDDEN
            elif a == 9:
                fl = fl | F_STRIKE
            elif a == 21:
                fl = fl & (-1 - F_BOLD)
            elif a == 22:
                fl = fl & (-1 - F_BOLD - F_DIM)
            elif a == 23:
                fl = fl & (-1 - F_ITALIC)
            elif a == 24:
                fl = fl & (-1 - F_UNDER)
            elif a == 27:
                fl = fl & (-1 - F_INVERSE)
            elif a == 28:
                fl = fl & (-1 - F_HIDDEN)
            elif a == 29:
                fl = fl & (-1 - F_STRIKE)
            elif a >= 30 and a <= 37:
                self.screens[0].cur.fg = a - 30
            elif a >= 40 and a <= 47:
                self.screens[0].cur.bg = a - 40
            elif a >= 90 and a <= 97:
                self.screens[0].cur.fg = a - 90 + 8
            elif a >= 100 and a <= 107:
                self.screens[0].cur.bg = a - 100 + 8
            elif a == 39:
                self.screens[0].cur.fg = -1
            elif a == 49:
                self.screens[0].cur.bg = -1
            elif a == 38 or a == 48 or a == 58:
                var c = -2
                if len(p) == 1:
                    # 38;2;r;g;b and 38;5;n: the color in the next params
                    # vte reads them one at a time, stopping at the first
                    # that does not fit
                    var vals: list[int] = []
                    while k < len(groups) and len(vals) < 4:
                        var v = groups[k][0]
                        vals.append(v)
                        k += 1
                        if len(vals) == 1 and v != 2 and v != 5:
                            break
                        if len(vals) > 1 and v > 255:
                            break
                        if len(vals) == 2 and vals[0] == 5:
                            break
                    c = __sgr_color(vals)
                else:
                    # 38:2::r:g:b, 38:2:r:g:b, 38:5:n
                    var vals: list[int] = []
                    var start = 2 if len(p) > 5 else 1
                    vals.append(p[1])
                    for j in range(start + 1, len(p)):
                        vals.append(p[j])
                    if start == 1:
                        vals = []
                        for j in range(1, len(p)):
                            vals.append(p[j])
                    c = __sgr_color(vals)
                if c != -2 and a == 38:
                    self.screens[0].cur.fg = c
                elif c != -2 and a == 48:
                    self.screens[0].cur.bg = c
            self.screens[0].cur.fl = fl

    def __set_private_mode(var self, m: int, on: bool):
        """DECSET and DECRST.

        m: the mode's number.
        on: set (true) or reset.
        """
        if m == 1049:
            if on != ((self.mode & M_ALT_SCREEN) != 0):
                self.__swap_alt()
            return
        if m == 6:
            self.__mode_bit(M_ORIGIN, on)
            if on:
                self.__goto(0, 0)
            return
        if m == 3:
            self.__deccolm()
            return
        if m == 1000 or m == 1002 or m == 1003:
            var bit = M_MOUSE_CLICK if m == 1000 else (M_MOUSE_DRAG if m == 1002 else M_MOUSE_MOTION)
            if on:
                self.mode = (self.mode & (-1 - M_MOUSE_MODE)) | bit
            else:
                self.mode = self.mode & (-1 - bit)
            return
        if m == 1006 or m == 1005:
            var bit = M_SGR_MOUSE if m == 1006 else M_UTF8_MOUSE
            var other = M_UTF8_MOUSE if m == 1006 else M_SGR_MOUSE
            if on:
                self.mode = (self.mode & (-1 - other)) | bit
            else:
                self.mode = self.mode & (-1 - bit)
            return
        var b = __private_bit(m)
        if b != 0:
            self.__mode_bit(b, on)

    def __mode_bit(var self, bit: int, on: bool):
        """Set or clear a mode bit.

        bit: the bit.
        on: set it.
        """
        if on:
            self.mode = self.mode | bit
        else:
            self.mode = self.mode & (-1 - bit)

    def __report_private_mode(var self, m: int):
        """DECRQM for a private mode: CSI ? m ; state $ y.

        m: the mode's number.
        """
        var state = 0
        if m == 1049:
            state = 1 if (self.mode & M_ALT_SCREEN) != 0 else 2
        elif m == 2026:
            state = 2
        elif m == 12:
            state = 2
        elif m == 1000 or m == 1002 or m == 1003 or m == 1005 or m == 1006 or m == 1 or m == 6 or m == 7 or m == 25 or m == 1004 or m == 1007 or m == 1042 or m == 2004:
            var bit = __private_bit(m)
            if m == 1000:
                bit = M_MOUSE_CLICK
            elif m == 1002:
                bit = M_MOUSE_DRAG
            elif m == 1003:
                bit = M_MOUSE_MOTION
            elif m == 1005:
                bit = M_UTF8_MOUSE
            elif m == 1006:
                bit = M_SGR_MOUSE
            state = 1 if (self.mode & bit) != 0 else 2
        self.__reply(f"\x1b[?{m};{state}$y")

    def __csi(var self, action: int, groups: list[list[int]], inter: list[int]):
        """A CSI sequence.

        action: its final byte.
        groups: its parameters, each with its subparameters.
        inter: its intermediate (and private marker) bytes.
        """
        var ni = len(inter)
        var i0 = inter[0] if ni > 0 else 0
        var a = action
        if a == 99:
            # DA: the first intermediate decides, whatever follows
            if __p(groups, 0, 0) == 0:
                if ni == 0:
                    self.__reply("\x1b[?6c")
                elif i0 == 62:
                    self.__reply("\x1b[>0;2600;1c")
            return
        if ni == 0:
            if a == 64:
                self.__insert_blank(__p(groups, 0, 1))
            elif a == 65:
                self.__goto(self.screens[0].cur.line - __p(groups, 0, 1), self.screens[0].cur.col)
            elif a == 66 or a == 101:
                self.__goto(self.screens[0].cur.line + __p(groups, 0, 1), self.screens[0].cur.col)
            elif a == 98:
                if self.preceding >= 0:
                    var c = self.preceding
                    for r in range(__p(groups, 0, 1)):
                        self.input(c)
            elif a == 67 or a == 97:
                self.screens[0].cur.col = min(
                    self.screens[0].cur.col + __p(groups, 0, 1),
                    self.screens[0].cols - 1,
                )
                self.screens[0].cur.wrap = false
            elif a == 68:
                self.screens[0].cur.col = max(self.screens[0].cur.col - __p(groups, 0, 1), 0)
                self.screens[0].cur.wrap = false
            elif a == 100:
                self.__goto(__p(groups, 0, 1) - 1, self.screens[0].cur.col)
            elif a == 69:
                self.__goto(self.screens[0].cur.line + __p(groups, 0, 1), 0)
            elif a == 70:
                self.__goto(self.screens[0].cur.line - __p(groups, 0, 1), 0)
            elif a == 71 or a == 96:
                self.__goto(self.screens[0].cur.line, __p(groups, 0, 1) - 1)
            elif a == 103:
                var m = __p(groups, 0, 0)
                if m == 0:
                    self.tabs[self.screens[0].cur.col] = false
                elif m == 3:
                    for c in range(len(self.tabs)):
                        self.tabs[c] = false
            elif a == 72 or a == 102:
                self.__goto(__p(groups, 0, 1) - 1, __p(groups, 1, 1) - 1)
            elif a == 104 or a == 108:
                for p in groups:
                    if p[0] == 4:
                        self.__mode_bit(M_INSERT, a == 104)
                    elif p[0] == 20:
                        self.__mode_bit(M_LNM, a == 104)
            elif a == 73:
                self.__move_forward_tabs(__p(groups, 0, 1))
            elif a == 74:
                var m = __p(groups, 0, 0)
                if m <= 3:
                    self.__clear_screen(m)
            elif a == 75:
                var m = __p(groups, 0, 0)
                if m <= 2:
                    self.__clear_line(m)
            elif a == 76:
                self.__insert_lines(__p(groups, 0, 1))
            elif a == 77:
                self.__delete_lines(__p(groups, 0, 1))
            elif a == 109:
                self.__sgr(groups)
            elif a == 110:
                var m = __p(groups, 0, 0)
                if m == 5:
                    self.__reply("\x1b[0n")
                elif m == 6:
                    self.__reply(
                        f"\x1b[{self.screens[0].cur.line + 1};{self.screens[0].cur.col + 1}R",
                    )
            elif a == 80:
                self.__delete_chars(__p(groups, 0, 1))
            elif a == 114:
                var top = __p(groups, 0, 1)
                var bottom = 0
                if len(groups) > 1:
                    bottom = groups[1][0]
                self.__set_scroll_region(top, bottom)
            elif a == 83:
                self.__scroll_up(__p(groups, 0, 1))
            elif a == 115:
                self.screens[0].saved = self.screens[0].cur.copy()
            elif a == 84:
                self.__scroll_down(__p(groups, 0, 1))
            elif a == 116:
                var m = __p(groups, 0, 1)
                if m == 14:
                    self.__reply(f"\x1b[4;{self.screens[0].rows * 16};{self.screens[0].cols * 8}t")
                elif m == 18:
                    self.__reply(f"\x1b[8;{self.screens[0].rows};{self.screens[0].cols}t")
                elif m == 22:
                    if len(self.titles) >= 4096:
                        self.titles.pop(0)
                    self.titles.append(self.own_title)
                elif m == 23:
                    match self.titles.pop():
                        case Some(t):
                            self.own_title = t
                            self.title = t
                        case None:
                            pass
            elif a == 117:
                self.screens[0].cur = self.screens[0].saved.copy()
            elif a == 88:
                self.__erase_chars(__p(groups, 0, 1))
            elif a == 90:
                self.__move_backward_tabs(__p(groups, 0, 1))
            return
        if ni == 1 and i0 == 63:
            if a == 104 or a == 108:
                for p in groups:
                    if p[0] == 2026 and a == 104:
                        self.sync_on = true
                        self.sync_until = perf_counter() + SYNC_TIMEOUT
                        self.stopped = true
                    self.__set_private_mode(p[0], a == 104)
            elif a == 117:
                var top_mode = 0
                if len(self.kb) > 0:
                    top_mode = self.kb[len(self.kb) - 1]
                self.__reply(f"\x1b[?{top_mode}u")
            return
        if ni == 1 and i0 == 62:
            if a == 117:
                var f = __p(groups, 0, 0) & 31
                self.kb.append(f)
                self.__set_kb(f, 1)
            return
        if ni == 1 and i0 == 60:
            if a == 117:
                var n = __p(groups, 0, 1)
                while n > 0 and len(self.kb) > 0:
                    self.kb.pop()
                    n -= 1
                var top_mode = 0
                if len(self.kb) > 0:
                    top_mode = self.kb[len(self.kb) - 1]
                self.__set_kb(top_mode, 1)
            return
        if ni == 1 and i0 == 61:
            if a == 117:
                var f = __p(groups, 0, 0) & 31
                var how = __p(groups, 1, 1)
                self.__set_kb(f, how if how == 2 or how == 3 else 1)
            return
        if ni == 1 and i0 == 36 and a == 112:
            var m = __p(groups, 0, 0)
            var state = 0
            if m == 4:
                state = 1 if (self.mode & M_INSERT) != 0 else 2
            elif m == 20:
                state = 1 if (self.mode & M_LNM) != 0 else 2
            self.__reply(f"\x1b[{m};{state}$y")
            return
        if ni == 2 and i0 == 63 and inter[1] == 36 and a == 112:
            self.__report_private_mode(__p(groups, 0, 0))
            return

    def __move_forward_tabs(var self, count: int):
        """CHT: forward to tab stops.

        count: how many.
        """
        for k in range(count):
            var col = self.screens[0].cur.col
            if col == self.screens[0].cols - 1:
                break
            for i in range(col + 1, self.screens[0].cols):
                col = i
                if self.tabs[i]:
                    break
            self.screens[0].cur.col = col

    def __move_backward_tabs(var self, count: int):
        """CBT: back to tab stops.

        count: how many.
        """
        for k in range(count):
            var col = self.screens[0].cur.col
            if col == 0:
                break
            var i = col - 1
            while i >= 0:
                if self.tabs[i]:
                    col = i
                    break
                i -= 1
            self.screens[0].cur.col = col

    def __esc(var self, inter: list[int], b: int):
        """An escape sequence.

        inter: its intermediate bytes.
        b: its final byte.
        """
        var ni = len(inter)
        if b == 66 or b == 48:
            if ni == 1 and inter[0] >= 40 and inter[0] <= 43:
                self.screens[0].cur.set_charset(inter[0] - 40, 1 if b == 48 else 0)
            return
        if ni == 1 and inter[0] == 35 and b == 56:
            # DECALN: the screen filled with E
            for y in range(self.screens[0].rows):
                var i = self.screens[0].idx(y)
                for c in range(self.screens[0].cols):
                    self.screens[0].cp[i][c] = 69
                    self.screens[0].st[i][c] = 0
            return
        if ni != 0:
            return
        if b == 68:
            self.linefeed()
        elif b == 69:
            self.linefeed()
            self.__carriage_return()
        elif b == 72:
            self.tabs[self.screens[0].cur.col] = true
        elif b == 77:
            self.__reverse_index()
        elif b == 90:
            self.__reply("\x1b[?6c")
        elif b == 99:
            self.__reset_state()
        elif b == 55:
            self.screens[0].saved = self.screens[0].cur.copy()
        elif b == 56:
            self.screens[0].cur = self.screens[0].saved.copy()
        elif b == 61:
            self.mode = self.mode | M_APP_KEYPAD
        elif b == 62:
            self.mode = self.mode & (-1 - M_APP_KEYPAD)

    def __execute(var self, b: int):
        """A C0 control.

        b: its byte.
        """
        if b == 9:
            self.__put_tab(1)
        elif b == 8:
            self.__backspace()
        elif b == 13:
            self.__carriage_return()
        elif b == 10 or b == 11 or b == 12:
            self.linefeed()
        elif b == 7:
            self.bell = true
        elif b == 15:
            self.charset = 0
        elif b == 14:
            self.charset = 1

    def __osc(var self, bell: bool):
        """An OSC string: the title, the palette, the clipboard.

        bell: it ended with BEL (else ST): a reply ends the same way.
        """
        var n = len(self.osc_ends)
        if n == 0:
            return
        var parts: list[list[uint8]] = []
        var begin = 0
        for e in self.osc_ends:
            parts.append(self.osc[begin:e])
            begin = e
        if len(parts[0]) == 0:
            return
        var term = "\x07" if bell else "\x1b\\"
        var code = __ascii(parts[0])
        if code == "0" or code == "2":
            if n >= 2:
                var texts: list[str] = []
                for k in range(1, n):
                    try:
                        texts.append(decode_utf8(parts[k]))
                    except ValueError:
                        pass
                self.title = ";".join(texts).trim()
                self.own_title = self.title
        elif code == "4":
            if n <= 1 or n % 2 == 0:
                return
            var k = 1
            while k + 1 < n:
                var idx = __small_number(parts[k])
                if idx >= 0:
                    var c = __xparse_color(parts[k + 1])
                    if c >= 0:
                        self.colors[idx] = c
                    elif __ascii(parts[k + 1]) == "?":
                        self.__color_reply(f"4;{idx}", idx, term)
                k += 2
        elif code == "10" or code == "11" or code == "12":
            if n >= 2:
                var dyn = __small_number(parts[0])
                for k in range(1, n):
                    var index = 256 + dyn - 10
                    if index > 258:
                        break
                    var c = __xparse_color(parts[k])
                    if c >= 0:
                        self.colors[index] = c
                    elif __ascii(parts[k]) == "?":
                        self.__color_reply(f"{dyn}", index, term)
                    dyn += 1
        elif code == "52":
            if n < 3:
                return
            var which = 99
            if len(parts[1]) > 0:
                which = int(parts[1][0])
            if __ascii(parts[2]) == "?":
                return
            if which != 99 and which != 112 and which != 115:
                return
            var text = __ascii(parts[2])
            if not __strict_base64(text):
                return
            try:
                var raw = b64decode(text)
                self.clipboard.append(decode_utf8(raw))
            except ValueError:
                pass
        elif code == "104":
            if n == 1 or len(parts[1]) == 0:
                self.colors.clear()
                return
            for k in range(1, n):
                var idx = __small_number(parts[k])
                if idx >= 0:
                    self.colors.remove(idx)
        elif code == "110":
            self.colors.remove(256)
        elif code == "111":
            self.colors.remove(257)
        elif code == "112":
            self.colors.remove(258)

    def __color_reply(var self, prefix: str, index: int, term: str):
        """Answer a color query with the theme's color.

        prefix: the query's code (`4;i`, `10`, `11`).
        index: the color: 0-255 the palette, 256 the text, 257 the
            background.
        term: the terminator.
        """
        var c = 0
        var t = len(self.theme) == 18
        if index == 256:
            c = self.theme[0] if t else 13684944
        elif index == 257:
            c = self.theme[1] if t else 1842204
        elif index < 16 and t:
            c = self.theme[2 + index]
        else:
            c = palette_rgb(index & 255)
        var r = (c >> 16) & 255
        var g = (c >> 8) & 255
        var b = c & 255
        self.__reply(f"\x1b]{prefix};rgb:{r:02x}{r:02x}/{g:02x}{g:02x}/{b:02x}{b:02x}{term}")

    # ---- the parser (vte's states) -------------------------------------

    def __reset_params(var self):
        """Forget the parameters and intermediates collected."""
        self.inter.clear()
        self.ignoring = false
        self.param = 0
        self.nparams = 0
        self.cur_sub = 0

    def __collect(var self, b: int):
        """An intermediate byte.

        b: the byte.
        """
        if len(self.inter) == 2:
            self.ignoring = true
        else:
            self.inter.append(b)

    def __push(var self, v: int, sub: bool):
        """A parameter (or a subparameter of the current one).

        v: its value.
        sub: whether it continues the current parameter.
        """
        if self.nparams == MAX_PARAMS:
            self.ignoring = true
            return
        self.subs[self.nparams - self.cur_sub] = self.cur_sub + 1
        self.params[self.nparams] = v
        if sub:
            self.cur_sub += 1
        else:
            self.cur_sub = 0
        self.nparams += 1
        self.param = 0

    def __digit(var self, b: int):
        """A digit of the current parameter.

        b: the byte.
        """
        if self.nparams == MAX_PARAMS:
            self.ignoring = true
        else:
            self.param = min(self.param * 10 + b - 48, 65535)

    def __groups(self) -> list[list[int]]:
        """The parameters, each with its subparameters.

        returns: them.
        """
        var out: list[list[int]] = []
        var i = 0
        while i < self.nparams:
            var n = self.subs[i]
            var grp: list[int] = []
            for k in range(i, i + n):
                grp.append(self.params[k])
            out.append(move grp)
            i += n
        return out

    def __csi_dispatch(var self, b: int):
        """A CSI sequence's final byte.

        b: the byte.
        """
        if self.nparams == MAX_PARAMS:
            self.ignoring = true
        else:
            self.__push(self.param, false)
        self.state = S_GROUND
        if self.ignoring or len(self.inter) > 2:
            return
        self.__csi(b, self.__groups(), self.inter.clone())

    def __anywhere(var self, b: int):
        """The bytes that act in every state: CAN and SUB end a sequence,
        ESC starts one.

        b: the byte.
        """
        if b == 24 or b == 26:
            self.__execute(b)
            self.state = S_GROUND
        elif b == 27:
            self.__reset_params()
            self.state = S_ESC

    def __print(var self, c: int):
        """A character to print (C0 and C1 controls are executed).

        c: its code point.
        """
        if c < 32 or (c >= 128 and c < 160):
            self.__execute(c)
            return
        self.input(c)
        self.preceding = c

    def __osc_end(var self, b: int):
        """The end of an OSC string.

        b: the byte that ended it.
        """
        if len(self.osc_ends) < MAX_OSC_PARAMS:
            self.osc_ends.append(len(self.osc))
        self.__osc(b == 7)
        self.osc.clear()
        self.osc_ends.clear()

    def __byte(var self, b: int):
        """One byte of the program's output.

        b: the byte.
        """
        var st = self.state
        if st == S_GROUND:
            if self.u_need > 0:
                if b >= self.u_lo and b <= self.u_hi:
                    self.u_cp = (self.u_cp << 6) | (b & 63)
                    self.u_need -= 1
                    self.u_lo = 128
                    self.u_hi = 191
                    if self.u_need == 0:
                        self.__print(self.u_cp)
                    return
                self.u_need = 0
                self.__print(65533)
            if b < 128:
                if b == 27:
                    self.__reset_params()
                    self.state = S_ESC
                else:
                    self.__print(b)
                return
            self.u_lo = 128
            self.u_hi = 191
            if b >= 194 and b <= 223:
                self.u_need = 1
                self.u_cp = b & 31
            elif b >= 224 and b <= 239:
                self.u_need = 2
                self.u_cp = b & 15
                if b == 224:
                    self.u_lo = 160
                elif b == 237:
                    self.u_hi = 159
            elif b >= 240 and b <= 244:
                self.u_need = 3
                self.u_cp = b & 7
                if b == 240:
                    self.u_lo = 144
                elif b == 244:
                    self.u_hi = 143
            elif b > 159:
                self.__print(65533)
            return
        if st == S_ESC:
            if b < 24 or b == 25 or (b >= 28 and b <= 31):
                self.__execute(b)
            elif b >= 32 and b <= 47:
                self.__collect(b)
                self.state = S_ESC_INTER
            elif b == 80:
                self.__reset_params()
                self.state = S_DCS_ENTRY
            elif b == 88 or b == 94 or b == 95:
                self.state = S_SOS
            elif b == 91:
                self.__reset_params()
                self.state = S_CSI_ENTRY
            elif b == 93:
                self.osc.clear()
                self.osc_ends.clear()
                self.state = S_OSC
            elif b >= 48 and b <= 126:
                self.state = S_GROUND
                self.__esc(self.inter.clone(), b)
            elif b == 24 or b == 26:
                self.__execute(b)
                self.state = S_GROUND
            return
        if st == S_ESC_INTER:
            if b < 24 or b == 25 or (b >= 28 and b <= 31):
                self.__execute(b)
            elif b >= 32 and b <= 47:
                self.__collect(b)
            elif b >= 48 and b <= 126:
                self.state = S_GROUND
                self.__esc(self.inter.clone(), b)
            elif b != 127:
                self.__anywhere(b)
            return
        if st == S_CSI_ENTRY or st == S_CSI_PARAM:
            if b < 24 or b == 25 or (b >= 28 and b <= 31):
                self.__execute(b)
            elif b >= 32 and b <= 47:
                self.__collect(b)
                self.state = S_CSI_INTER
            elif b >= 48 and b <= 57:
                self.__digit(b)
                self.state = S_CSI_PARAM
            elif b == 58:
                self.__push(self.param, true)
                self.state = S_CSI_PARAM
            elif b == 59:
                self.__push(self.param, false)
                self.state = S_CSI_PARAM
            elif b >= 60 and b <= 63:
                if st == S_CSI_ENTRY:
                    self.__collect(b)
                    self.state = S_CSI_PARAM
                else:
                    self.state = S_CSI_IGNORE
            elif b >= 64 and b <= 126:
                self.__csi_dispatch(b)
            elif b != 127 or st == S_CSI_ENTRY:
                self.__anywhere(b)
            return
        if st == S_CSI_INTER:
            if b < 24 or b == 25 or (b >= 28 and b <= 31):
                self.__execute(b)
            elif b >= 32 and b <= 47:
                self.__collect(b)
            elif b >= 48 and b <= 63:
                self.state = S_CSI_IGNORE
            elif b >= 64 and b <= 126:
                self.__csi_dispatch(b)
            else:
                self.__anywhere(b)
            return
        if st == S_CSI_IGNORE:
            if b < 24 or b == 25 or (b >= 28 and b <= 31):
                self.__execute(b)
            elif b >= 64 and b <= 126:
                self.state = S_GROUND
            elif b < 32 or b > 127:
                self.__anywhere(b)
            return
        if st == S_DCS_ENTRY or st == S_DCS_PARAM or st == S_DCS_INTER:
            if b < 24 or b == 25 or (b >= 28 and b <= 31) or b == 127:
                pass
            elif b >= 32 and b <= 47:
                self.__collect(b)
                self.state = S_DCS_INTER
            elif b >= 48 and b <= 63:
                if st == S_DCS_INTER or (st == S_DCS_PARAM and b >= 60):
                    self.state = S_DCS_IGNORE
                elif b >= 60:
                    self.__collect(b)
                    self.state = S_DCS_PARAM
                elif b == 58:
                    self.__push(self.param, true)
                    self.state = S_DCS_PARAM
                elif b == 59:
                    self.__push(self.param, false)
                    self.state = S_DCS_PARAM
                else:
                    self.__digit(b)
                    self.state = S_DCS_PARAM
            elif b >= 64 and b <= 126:
                self.state = S_DCS_PASS
            else:
                self.__anywhere(b)
            return
        if st == S_DCS_PASS:
            if b == 24 or b == 26:
                self.__execute(b)
                self.state = S_GROUND
            elif b == 27:
                self.__reset_params()
                self.state = S_ESC
            elif b == 156:
                self.state = S_GROUND
            return
        if st == S_OSC:
            if b == 7:
                self.__osc_end(b)
                self.state = S_GROUND
            elif b == 24 or b == 26:
                self.__osc_end(b)
                self.__execute(b)
                self.state = S_GROUND
            elif b == 27:
                self.__osc_end(b)
                self.__reset_params()
                self.state = S_ESC
            elif b == 59:
                if len(self.osc_ends) < MAX_OSC_PARAMS:
                    self.osc_ends.append(len(self.osc))
            elif b < 32:
                pass
            else:
                self.osc.append(uint8(b))
            return
        # DCS ignore, SOS/PM/APC strings
        self.__anywhere(b)

    # ---- feeding, synchronized updates ---------------------------------

    def feed(var self, data: list[uint8]):
        """The program's output.

        data: its bytes.
        """
        var n = len(data)
        var i = 0
        while i < n:
            if self.sync_on:
                i += self.__advance_sync(data, i)
                continue
            var b = int(data[i])
            if b >= 32 and b < 127 and self.state == S_GROUND and self.u_need == 0:
                var j = i + 1
                while j < n and int(data[j]) >= 32 and int(data[j]) < 127:
                    j += 1
                i = self.__ascii_run(data, i, j)
                continue
            self.__byte(b)
            i += 1
            self.stopped = false

    def __ascii_run(var self, data: list[uint8], start: int, end: int) -> int:
        """Print a run of printable ASCII: whole stretches of a line at
        once, through `input` where a byte needs more (a wrap, a wide
        character's cell, insert mode, the line-drawing charset).

        data: the bytes.
        start: the run's first.
        end: the byte after its last.
        returns: where the run ends.
        """
        var i = start
        while i < end:
            var simple = (self.mode & M_INSERT) == 0 and self.screens[0].cur.charset(self.charset) == 0 and not self.screens[0].cur.wrap
            if not simple:
                self.__print(int(data[i]))
                i += 1
                continue
            var k = min(end - i, self.screens[0].cols - self.screens[0].cur.col)
            var st = pack(self.screens[0].cur.fg, self.screens[0].cur.bg, self.screens[0].cur.fl)
            var w = self.screens[0].put_ascii(data, i, k, st)
            if w == 0:
                self.__print(int(data[i]))
                i += 1
            else:
                i += w
                self.preceding = int(data[i - 1])
        return end

    def feed_text(var self, s: str):
        """Text shown as if the program wrote it.

        s: the text.
        """
        self.feed(encode_utf8(s))

    def __advance_sync(var self, data: list[uint8], i: int) -> int:
        """Bytes that come during a synchronized update: kept until its
        end, its renewal or its overflow.

        data: the bytes.
        i: where the unprocessed ones start.
        returns: how many were taken.
        """
        var rest = len(data) - i
        if len(self.sync_buf) + rest >= SYNC_MAX - 1:
            self.__stop_sync(-1)
            var k = i
            while k < len(data):
                self.__byte(int(data[k]))
                k += 1
                if self.stopped:
                    self.stopped = false
                    break
            return k - i
        for k in range(i, len(data)):
            self.sync_buf.append(data[k])
        var blen = len(self.sync_buf)
        var start = max(blen - rest - 7, 0)
        var end = max(blen - 7, 0)
        var bsu = -1
        var k = end - 1
        while k >= start:
            if self.sync_buf[k] == uint8(27):
                if __matches(self.sync_buf, k, "\x1b[?2026h"):
                    self.sync_until = perf_counter() + SYNC_TIMEOUT
                    bsu = k
                elif __matches(self.sync_buf, k, "\x1b[?2026l"):
                    self.__stop_sync(bsu)
                    break
            k -= 1
        return rest

    def __stop_sync(var self, bsu: int):
        """End a synchronized update: apply what it held (up to a new
        update's start, which goes on).

        bsu: where a new update starts in the held bytes (-1: none).
        """
        var buf = self.sync_buf.clone()
        var upto = bsu if bsu >= 0 else len(buf)
        for k in range(upto):
            self.__byte(int(buf[k]))
        self.stopped = false
        if bsu >= 0:
            self.sync_buf = buf[bsu:]
        else:
            self.sync_on = false
            self.sync_buf.clear()

    def syncing(self) -> bool:
        """Whether a synchronized update is held (the screen shows the
        state before it).

        returns: whether one is.
        """
        return self.sync_on

    def flush_sync(var self):
        """Apply a held synchronized update now."""
        if self.sync_on:
            self.__stop_sync(-1)

    def tick(var self):
        """Apply a synchronized update held past its timeout (150 ms)."""
        if self.sync_on and perf_counter() >= self.sync_until:
            self.__stop_sync(-1)

    # ---- what the screen shows -----------------------------------------

    def __color(self, c: int) -> int:
        """A cell color as shown: a palette entry the program set is its
        true color.

        c: the color.
        returns: patty's color.
        """
        if c >= 0 and c < 256:
            match self.colors.get(c):
                case Some(v):
                    return RGB_BIT | v
                case None:
                    pass
        return c

    def render(self) -> str:
        """The visible cells as styled runs: a line per row, each run
        `\\x01col,fg,bg,attrs\\x02text` (the trailing blank cells left
        out); selected cells have REVERSE toggled.

        returns: the runs.
        """
        var sel = self.__sel_range()
        var has_sel = len(sel) == 4
        var off = self.screens[0].offset
        var rows = self.screens[0].rows
        var cols = self.screens[0].cols
        var out: list[str] = []
        for r in range(rows):
            if r > 0:
                out.append("\n")
            var line = r - off
            if line < -self.screens[0].hist():
                # above the history (the view scrolled past it): blank
                continue
            var i = self.screens[0].idx(line)
            var last = 0
            for c in range(cols):
                var st = self.screens[0].st[i][c]
                var base = self.__base(self.screens[0].cp[i][c])
                var blank = (base == 32 or base == 0) and ((st >> BG_SHIFT) & CODE_MASK) == 0 and (st_fl(st) & (F_INVERSE | F_UNDER)) == 0
                if not blank or (has_sel and __sel_contains(sel, line, c)):
                    last = c + 1
            var cur_fg = -9
            var cur_bg = -9
            var cur_at = -9
            var c = 0
            while c < last:
                var st = self.screens[0].st[i][c]
                var fl = st_fl(st)
                if (fl & (F_SPACER | F_LEAD)) != 0:
                    c += 1
                    if (fl & F_LEAD) != 0:
                        cur_at = -9
                    continue
                var fg = self.__color(st_fg(st))
                var bg = self.__color(st_bg(st))
                var at = fl & ATTRS
                if has_sel and __sel_contains(sel, line, c):
                    at = at ^ 32
                if (fl & F_HIDDEN) != 0:
                    fg = bg
                if fg != cur_fg or bg != cur_bg or at != cur_at:
                    out.append(f"\x01{c},{fg},{bg},{at}\x02")
                    cur_fg = fg
                    cur_bg = bg
                    cur_at = at
                var cp = self.screens[0].cp[i][c]
                var base = self.__base(cp)
                if base == 0 or base == 9 or base < 32 or base == 127:
                    out.append(" ")
                else:
                    out.append(str(char(base)))
                if cp < 0:
                    var t = self.marks[-cp - 1]
                    out.append(t[1:])
                if (fl & F_WIDE) != 0:
                    cur_at = -9
                    c += 2
                else:
                    c += 1
        return "".join(out)

    def cursor(self) -> int:
        """The cursor on the visible screen.

        returns: row * 65536 + col, -1 when hidden or scrolled out of view.
        """
        if (self.mode & M_SHOW_CURSOR) == 0:
            return -1
        var line = self.screens[0].cur.line
        var col = self.screens[0].cur.col
        if (st_fl(self.__cell_st(line, col)) & F_SPACER) != 0:
            col -= 1
        var row = line + self.screens[0].offset
        if row < 0 or row >= self.screens[0].rows:
            return -1
        return row * 65536 + col

    def scroll(var self, delta: int, bottom: bool) -> int:
        """Scroll the view through the history.

        delta: lines up (negative: down).
        bottom: back to the live screen instead.
        returns: the lines scrolled back after it.
        """
        if bottom:
            self.screens[0].offset = 0
        elif delta != 0:
            self.screens[0].offset = min(
                max(self.screens[0].offset + delta, 0),
                self.screens[0].hist(),
            )
        return self.screens[0].offset

    # ---- selection (alacritty's Selection) ------------------------------

    def select(var self, action: int, col: int, row: int):
        """Select with the mouse: 0 start at a visible cell, 1 extend to
        it, 2 clear, 3 the word there, 4 its line.

        action: the action.
        col: the cell's column.
        row: its row on the visible screen.
        """
        var line = row - self.screens[0].offset
        var c = min(max(col, 0), self.screens[0].cols - 1)
        if action == 0:
            self.anchor_l = line
            self.anchor_c = c
            self.anchor_ok = true
            self.__sel_new(1, line, c, 0)
        elif action == 1:
            if self.anchor_ok and self.sel_ty == 1:
                var before = line < self.anchor_l or (line == self.anchor_l and c < self.anchor_c)
                if before:
                    self.__sel_new(1, self.anchor_l, self.anchor_c, 1)
                    self.__sel_update(line, c, 0)
                else:
                    self.__sel_new(1, self.anchor_l, self.anchor_c, 0)
                    self.__sel_update(line, c, 1)
            elif self.sel_ty != 0:
                self.__sel_update(line, c, 1)
        elif action == 3:
            self.__sel_new(2, line, c, 0)
        elif action == 4:
            self.__sel_new(3, line, c, 0)
        else:
            self.sel_ty = 0

    def __sel_new(var self, ty: int, line: int, col: int, side: int):
        """A selection at a point.

        ty: its kind.
        line: the line.
        col: the column.
        side: the side of the cell.
        """
        self.sel_ty = ty
        self.sel_sl = line
        self.sel_sc = col
        self.sel_ss = side
        self.sel_el = line
        self.sel_ec = col
        self.sel_es = side

    def __sel_update(var self, line: int, col: int, side: int):
        """Move the selection's end.

        line: the line.
        col: the column.
        side: the side of the cell.
        """
        self.sel_el = line
        self.sel_ec = col
        self.sel_es = side

    def __sel_range(self) -> list[int]:
        """The selected cells: the first's line and column, the last's.

        returns: [start line, start col, end line, end col], [] for none.
        """
        if self.sel_ty == 0:
            return []
        var sl = self.sel_sl
        var sc = self.sel_sc
        var ss = self.sel_ss
        var el = self.sel_el
        var ec = self.sel_ec
        var es = self.sel_es
        if sl > el or (sl == el and sc > ec):
            sl = self.sel_el
            sc = self.sel_ec
            ss = self.sel_es
            el = self.sel_sl
            ec = self.sel_sc
            es = self.sel_ss
        var topmost = -self.screens[0].hist()
        var bottom = self.screens[0].rows - 1
        var last = self.screens[0].cols - 1
        if el < topmost:
            return []
        sc = min(sc, last)
        ec = min(ec, last)
        if sl < topmost:
            sl = topmost
            sc = 0
        elif sl > bottom:
            sl = bottom
            sc = last
        if el > bottom:
            el = bottom
            ec = last
        if self.sel_ty == 1:
            var same = sl == el and sc == ec
            if same and ss == es:
                return []
            if ss == 1 and es == 0 and sl == el and sc + 1 == ec:
                return []
            if es == 0 and not same:
                if ec == 0:
                    ec = last
                    el -= 1
                else:
                    ec -= 1
            if ss == 1 and not same:
                sc += 1
                if sc == self.screens[0].cols:
                    sc = 0
                    sl += 1
            return [sl, sc, el, ec]
        if self.sel_ty == 3:
            while sl > topmost and (st_fl(self.__cell_st(sl - 1, last)) & F_WRAP) != 0:
                sl -= 1
            while el + 1 < self.screens[0].rows and (st_fl(self.__cell_st(el, last)) & F_WRAP) != 0:
                el += 1
            return [sl, 0, el, last]
        # words
        if sl == el and sc == ec:
            var m = self.__bracket(sl, sc)
            if len(m) == 2:
                if (m[0] == sl and m[1] < sc) or m[0] < sl:
                    return [m[0], m[1], el, ec]
                return [sl, sc, m[0], m[1]]
        var a = self.__semantic_left(sl, sc)
        var b = self.__semantic_right(el, ec)
        return [a[0], a[1], b[0], b[1]]

    def __is_escape_char(self, line: int, col: int) -> bool:
        """Whether a cell ends a word (alacritty's semantic escapes).

        line: its line.
        col: its column.
        returns: whether it does.
        """
        var st = self.__cell_st(line, col)
        if (st_fl(st) & (F_SPACER | F_LEAD)) != 0:
            return false
        var base = self.__base(self.__cell_cp(line, col))
        return SEMANTIC_ESCAPES.contains(str(char(base)))

    def __semantic_left(self, line: int, col: int) -> list[int]:
        """Where a word starts, leftwards from a cell.

        line: the cell's line.
        col: its column.
        returns: [line, col].
        """
        var l = max(line, -self.screens[0].hist())
        var c = col
        var last = self.screens[0].cols - 1
        var topmost = -self.screens[0].hist()
        var found = false
        while true:
            if l <= topmost and c <= 0:
                break
            var pl = l
            var pc = c - 1
            if c == 0:
                pl = l - 1
                pc = last
            if pc == last and (st_fl(self.__cell_st(pl, pc)) & F_WRAP) == 0:
                break
            l = pl
            c = pc
            if self.__is_escape_char(l, c):
                found = true
                break
        if not found:
            return [l, c]
        # one cell right, past wide spacers
        var bottom = self.screens[0].rows - 1
        var ol = l
        var oc = c
        while true:
            if l >= bottom and c >= last:
                return [ol, oc]
            if c >= last:
                l += 1
                c = 0
            else:
                c += 1
            if (st_fl(self.__cell_st(l, c)) & (F_SPACER | F_LEAD)) == 0:
                return [l, c]
        return [l, c]

    def __semantic_right(self, line: int, col: int) -> list[int]:
        """Where a word ends, rightwards from a cell.

        line: the cell's line.
        col: its column.
        returns: [line, col].
        """
        var l = max(line, -self.screens[0].hist())
        var c = col
        var last = self.screens[0].cols - 1
        var bottom = self.screens[0].rows - 1
        if c == last and (st_fl(self.__cell_st(l, c)) & F_WRAP) == 0:
            return [l, c]
        var found = false
        while true:
            if l >= bottom and c >= last:
                break
            if c >= last:
                l += 1
                c = 0
            else:
                c += 1
            if self.__is_escape_char(l, c):
                found = true
                break
            if c == last and (st_fl(self.__cell_st(l, c)) & F_WRAP) == 0:
                break
        if not found:
            return [l, c]
        # one cell left
        if c == 0:
            return [l - 1, last]
        return [l, c - 1]

    def __bracket(self, line: int, col: int) -> list[int]:
        """The bracket matching the one in a cell.

        line: the cell's line.
        col: its column.
        returns: [line, col] of the match, [] for none.
        """
        var start = self.__base(self.__cell_cp(line, col))
        var opens = "([{<"
        var closes = ")]}>"
        var ch = str(char(start))
        var forward = true
        var end_ch = ""
        if opens.contains(ch) and len(ch) == 1:
            end_ch = str(closes[opens.find(ch)])
        elif closes.contains(ch) and len(ch) == 1:
            forward = false
            end_ch = str(opens[closes.find(ch)])
        else:
            return []
        var l = line
        var c = col
        var last = self.screens[0].cols - 1
        var topmost = -self.screens[0].hist()
        var bottom = self.screens[0].rows - 1
        var skip = 0
        while true:
            if forward:
                if l >= bottom and c >= last:
                    break
                if c >= last:
                    l += 1
                    c = 0
                else:
                    c += 1
            else:
                if l <= topmost and c <= 0:
                    break
                if c == 0:
                    l -= 1
                    c = last
                else:
                    c -= 1
            var x = str(char(self.__base(self.__cell_cp(l, c))))
            if x == end_ch and skip == 0:
                return [l, c]
            elif x == ch:
                skip += 1
            elif x == end_ch:
                skip -= 1
        return []

    def __line_length(self, line: int) -> int:
        """The cells of a line up to its last character (all of a wrapped
        line).

        line: the line.
        returns: their count.
        """
        var i = self.screens[0].idx(line)
        var last = self.screens[0].cols - 1
        if (st_fl(self.screens[0].st[i][last]) & F_WRAP) != 0:
            return self.screens[0].cols
        var c = last
        while c >= 0:
            if self.screens[0].cp[i][c] != 32:
                return c + 1
            c -= 1
        return 0

    def __line_text(self, line: int, start: int, end: int, wide_wrapped: bool) -> str:
        """The text of some cells of a line (alacritty's line_to_string).

        line: the line.
        start: the first column.
        end: the last column.
        wide_wrapped: add the wide character a leading spacer stands for.
        returns: the text, a newline after a line's end.
        """
        var out: list[str] = []
        var i = self.screens[0].idx(line)
        var length = min(self.__line_length(line), end + 1)
        var s = start
        if (st_fl(self.screens[0].st[i][s]) & F_SPACER) != 0:
            s -= 1
        var tab_mode = false
        for c in range(s, length):
            var cp = self.screens[0].cp[i][c]
            var base = self.__base(cp)
            if tab_mode:
                if self.tabs[c] or base != 32:
                    tab_mode = false
                else:
                    continue
            if base == 9:
                tab_mode = true
            if (st_fl(self.screens[0].st[i][c]) & (F_SPACER | F_LEAD)) == 0:
                out.append(self.__text(cp))
        if end >= self.screens[0].cols - 1 and (length == 0 or (st_fl(self.screens[0].st[i][length - 1]) & F_WRAP) == 0):
            out.append("\n")
        if length == self.screens[0].cols and length >= 2 and (st_fl(self.screens[0].st[i][length - 1]) & F_LEAD) != 0 and wide_wrapped:
            if line - 1 >= -self.screens[0].hist():
                out.append(str(char(self.__base(self.__cell_cp(line - 1, 0)))))
        return "".join(out)

    def selection(self) -> str:
        """The selected text.

        returns: it ("" for none).
        """
        var r = self.__sel_range()
        if len(r) != 4:
            return ""
        var parts: list[str] = []
        for line in range(r[0], r[2] + 1):
            var sc = r[1] if line == r[0] else 0
            var ec = r[3] if line == r[2] else self.screens[0].cols - 1
            parts.append(self.__line_text(line, sc, ec, line == r[2]))
        var res = "".join(parts)
        if res.ends_with("\n"):
            res = res[0:len(res) - 1]
        if self.sel_ty == 3:
            res = res + "\n"
        return res

    # ---- the history as text --------------------------------------------

    def history(self) -> str:
        """The whole history and screen as text with SGR colors, lines
        ending in CR LF (a wrapped line continues without one), the
        trailing blank lines left out: what a new session shows above
        itself.

        returns: the text.
        """
        var lines: list[str] = []
        var wrapped_prev = false
        var cols = self.screens[0].cols
        for l in range(-self.screens[0].hist(), self.screens[0].rows):
            var i = self.screens[0].idx(l)
            var last = 0
            for c in range(cols):
                var base = self.__base(self.screens[0].cp[i][c])
                if not (base == 32 or base == 0) or ((self.screens[0].st[i][c] >> BG_SHIFT) & CODE_MASK) != 0:
                    last = c + 1
            var wraps = (st_fl(self.screens[0].st[i][cols - 1]) & F_WRAP) != 0
            if wraps:
                last = cols
            var parts: list[str] = []
            var cur = -1
            var have = false
            for c in range(last):
                var st = self.screens[0].st[i][c]
                var fl = st_fl(st)
                if (fl & (F_SPACER | F_LEAD)) != 0:
                    continue
                var key = st & ((ATTRS << FL_SHIFT) | COLORS_MASK)
                if not have or key != cur:
                    parts.append(
                        __sgr_text(self.__color(st_fg(st)), self.__color(st_bg(st)), fl & ATTRS),
                    )
                    cur = key
                    have = true
                var cp = self.screens[0].cp[i][c]
                var base = self.__base(cp)
                if base < 32:
                    parts.append(" ")
                else:
                    parts.append(str(char(base)))
                if cp < 0:
                    parts.append(self.marks[-cp - 1][1:])
            if have:
                parts.append("\x1b[0m")
            var s = "".join(parts)
            if wrapped_prev and len(lines) > 0:
                lines[len(lines) - 1] = lines[len(lines) - 1] + s
            else:
                lines.append(s)
            wrapped_prev = wraps
        while len(lines) > 0 and lines[len(lines) - 1].replace("\x1b[0m", "").trim() == "":
            lines.pop()
        var out = "\r\n".join(lines)
        if out != "":
            out = out + "\r\n"
        return out

    # ---- resizing -------------------------------------------------------

    def resize(var self, cols: int, rows: int):
        """A new size: the primary screen's lines reflowed (a line that
        wrapped joins or splits again), the cursor kept on its text.

        cols: the columns.
        rows: the lines.
        """
        var old_cols = self.screens[0].cols
        var old_rows = self.screens[0].rows
        if old_cols == cols and old_rows == rows:
            return
        var hist = self.screens[0].hist()
        var delta = rows - old_rows
        var min_delta = min(0, rows - self.screens[0].cur.line - 1)
        delta = min(max(delta, min_delta), hist)
        var is_alt = (self.mode & M_ALT_SCREEN) != 0
        self.screens[0].resize(not is_alt, rows, cols)
        self.screens[1].resize(is_alt, rows, cols)
        if old_cols != cols:
            self.sel_ty = 0
            while len(self.tabs) > cols:
                self.tabs.pop()
            while len(self.tabs) < cols:
                self.tabs.append(len(self.tabs) % 8 == 0)
        elif self.sel_ty != 0:
            self.__rotate_selection(0, max(rows, old_rows), -delta)
        self.region_top = 0
        self.region_end = rows

# ---- helpers ------------------------------------------------------------

def __row_clear(cp: list[int], st: list[int]) -> bool:
    """Whether every cell of a row is empty.

    cp: its characters.
    st: its styles.
    returns: whether they are.
    """
    for c in range(len(cp)):
        if not cell_empty(cp[c], st[c]):
            return false
    return true

def __strict_base64(s: str) -> bool:
    """Whether a text is canonical base64: the alphabet, a length of a
    multiple of 4, `=` only as the last one or two characters.

    s: the text.
    returns: whether it is.
    """
    var n = s.byte_len()
    if n % 4 != 0:
        return false
    var pad = 0
    for k in range(n):
        var c = int(s.byte(k))
        var ok = (c >= 65 and c <= 90) or (c >= 97 and c <= 122) or (c >= 48 and c <= 57) or c == 43 or c == 47
        if c == 61:
            pad += 1
            if k < n - 2:
                return false
        elif not ok or pad > 0:
            return false
    return pad <= 2

def __tabs(cols: int) -> list[bool]:
    """The tab stops of a new terminal: every eighth column.

    cols: the columns.
    returns: a flag per column.
    """
    var t: list[bool] = []
    for c in range(cols):
        t.append(c % 8 == 0)
    return t

def __p(groups: list[list[int]], i: int, default: int) -> int:
    """A parameter, its default when absent or 0.

    groups: the parameters.
    i: which.
    default: the default.
    returns: the value.
    """
    if i < len(groups) and groups[i][0] != 0:
        return groups[i][0]
    return default

def __sgr_color(vals: list[int]) -> int:
    """A color of SGR 38 or 48: `2;r;g;b` or `5;n`.

    vals: the values after 38 or 48.
    returns: patty's color, -2 when invalid.
    """
    if len(vals) >= 4 and vals[0] == 2:
        if vals[1] > 255 or vals[2] > 255 or vals[3] > 255:
            return -2
        return RGB_BIT | (vals[1] << 16) | (vals[2] << 8) | vals[3]
    if len(vals) >= 2 and vals[0] == 5:
        if vals[1] > 255:
            return -2
        return vals[1]
    return -2

def __private_bit(m: int) -> int:
    """The mode bit of a DEC private mode that is a plain flag.

    m: the mode's number.
    returns: the bit, 0 for the others.
    """
    if m == 1:
        return M_APP_CURSOR
    if m == 7:
        return M_LINE_WRAP
    if m == 25:
        return M_SHOW_CURSOR
    if m == 1004:
        return M_FOCUS
    if m == 1007:
        return M_ALT_SCROLL
    if m == 1042:
        return M_URGENCY
    if m == 2004:
        return M_BRACKETED_PASTE
    if m == 6:
        return M_ORIGIN
    return 0

def __ascii(b: list[uint8]) -> str:
    """Bytes as text (each byte a character).

    b: the bytes.
    returns: the text.
    """
    var parts: list[str] = []
    for x in b:
        parts.append(str(char(int(x))))
    return "".join(parts)

def __small_number(b: list[uint8]) -> int:
    """A decimal number of at most 255.

    b: its digits.
    returns: it, -1 when empty, not digits or too large.
    """
    if len(b) == 0:
        return -1
    var n = 0
    for x in b:
        var d = int(x) - 48
        if d < 0 or d > 9:
            return -1
        n = n * 10 + d
        if n > 255:
            return -1
    return n

def __hex(s: str) -> int:
    """A hexadecimal number.

    s: its digits.
    returns: it, -1 when not hexadecimal.
    """
    if s == "":
        return -1
    var n = 0
    for ch in s:
        var c = int(ch)
        var d = -1
        if c >= 48 and c <= 57:
            d = c - 48
        elif c >= 97 and c <= 102:
            d = c - 87
        elif c >= 65 and c <= 70:
            d = c - 55
        if d < 0:
            return -1
        n = n * 16 + d
    return n

def __xparse_color(b: list[uint8]) -> int:
    """A color in XParseColor's forms: `rgb:r/g/b` (1 to 4 hex digits
    each, scaled) or `#rgb` (1 to 4 digits each, truncated).

    b: its bytes.
    returns: 0xRRGGBB, -1 when it is not one.
    """
    var s = __ascii(b)
    if s.starts_with("#"):
        var body = s[1:]
        var item = len(body) / 3
        if item == 0:
            return -1
        var out = 0
        for k in range(3):
            var part = body[k * item:(k + 1) * item] if k < 2 else body[2 * item:]
            var v = __hex(part)
            if v < 0:
                return -1
            v = (v << 4) >> (4 * max(len(part) - 1, 0))
            out = (out << 8) | (v & 255)
        return out
    if s.starts_with("rgb:"):
        var ps = s[4:].split("/")
        if len(ps) != 3:
            return -1
        var out = 0
        for x in ps:
            if len(x) > 4:
                return -1
            var v = __hex(x)
            if v < 0:
                return -1
            var mx = (1 << (4 * len(x))) - 1
            out = (out << 8) | (255 * v / mx)
        return out
    return -1

def palette_rgb(i: int) -> int:
    """An xterm palette entry's color (patedit's: the 16 basic colors,
    the cube, the grays).

    i: the index, 0 to 255.
    returns: 0xRRGGBB.
    """
    var base = [
        0,
        13447473,
        900217,
        15066384,
        2388680,
        12337084,
        1157325,
        15066597,
        6710886,
        15813708,
        2347403,
        16119107,
        3903210,
        14053590,
        2734299,
        16777215,
    ]
    if i < 16:
        return base[i]
    if i < 232:
        var n = i - 16
        var r = n / 36
        var g = (n / 6) % 6
        var b = n % 6
        return (__level(r) << 16) | (__level(g) << 8) | __level(b)
    var v = 8 + (i - 232) * 10
    return (v << 16) | (v << 8) | v

def __level(v: int) -> int:
    """A level of the color cube.

    v: 0 to 5.
    returns: 0 to 255.
    """
    if v == 0:
        return 0
    return 55 + v * 40

def __matches(buf: list[uint8], at: int, s: str) -> bool:
    """Whether bytes hold an ASCII text at a position.

    buf: the bytes.
    at: the position.
    s: the text.
    returns: whether they do.
    """
    var n = s.byte_len()
    if at + n > len(buf):
        return false
    for k in range(n):
        if int(buf[at + k]) != int(s.byte(k)):
            return false
    return true

def __sgr_text(fg: int, bg: int, at: int) -> str:
    """The SGR sequence that sets a style from scratch.

    fg: the text color.
    bg: the background.
    at: the attributes.
    returns: the sequence.
    """
    var parts: list[str] = ["\x1b[0"]
    if (at & 1) != 0:
        parts.append(";1")
    if (at & 2) != 0:
        parts.append(";2")
    if (at & 4) != 0:
        parts.append(";3")
    if (at & 8) != 0:
        parts.append(";4")
    if (at & 32) != 0:
        parts.append(";7")
    if (at & 64) != 0:
        parts.append(";9")
    if fg >= RGB_BIT:
        parts.append(f";38;2;{(fg >> 16) & 255};{(fg >> 8) & 255};{fg & 255}")
    elif fg >= 0:
        parts.append(f";38;5;{fg}")
    if bg >= RGB_BIT:
        parts.append(f";48;2;{(bg >> 16) & 255};{(bg >> 8) & 255};{bg & 255}")
    elif bg >= 0:
        parts.append(f";48;5;{bg}")
    parts.append("m")
    return "".join(parts)

def __sel_contains(r: list[int], line: int, col: int) -> bool:
    """Whether a selection range holds a cell.

    r: [start line, start col, end line, end col].
    line: the cell's line.
    col: its column.
    returns: whether it does.
    """
    return r[0] <= line and r[2] >= line and (r[1] <= col or r[0] != line) and (r[3] >= col or r[2] != line)

def new_vt(cols: int, rows: int, history: int) -> Vt:
    """A terminal, empty.

    cols: its columns.
    rows: its lines.
    history: the lines of history it keeps.
    returns: it.
    """
    var c = max(cols, 2)
    var r = max(rows, 1)
    var titles: list[str] = []
    var kb: list[int] = []
    var kb2: list[int] = []
    var colors: dict[int, int] = {}
    var theme: list[int] = []
    var replies: list[str] = []
    var clip: list[str] = []
    var marks: list[str] = []
    var screens: list[VtGrid] = []
    screens.append(new_grid(r, c, history))
    screens.append(new_grid(r, c, 0))
    var v = Vt(
        move screens,
        __tabs(c),
        move titles,
        move kb,
        move kb2,
        move colors,
        move theme,
        move replies,
        move clip,
        move marks,
    )
    v.init_parser()
    v.region_end = r
    return v
