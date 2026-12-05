"""patty.layout: rectangles of cells and how to split one.

    var parts = split_cols(Rect(0, 0, 80, 24), [fixed(20), fraction(1)])
    # parts[0] is Rect(0, 0, 20, 24), parts[1] is Rect(20, 0, 60, 24)

A size is `fixed(n)` cells, `percent(p)` of the space split, or
`fraction(k)`: a share, by weight, of what the fixed and percent sizes
leave.
"""

@copy
class Rect:
    """A rectangle of cells.

    x: its left column (0 is the screen's first).
    y: its top row.
    w: its width in cells.
    h: its height in rows.
    """
    x: int
    y: int
    w: int
    h: int

    def right(self) -> int:
        """The column after its last.

        returns: x + w.
        """
        return self.x + self.w

    def bottom(self) -> int:
        """The row after its last.

        returns: y + h.
        """
        return self.y + self.h

    def contains(self, x: int, y: int) -> bool:
        """Whether a cell is inside.

        x: the cell's column.
        y: its row.
        returns: true when inside.
        """
        return x >= self.x and x < self.x + self.w and y >= self.y and y < self.y + self.h

    def is_empty(self) -> bool:
        """Whether it holds no cell.

        returns: true when its width or height is 0.
        """
        return self.w <= 0 or self.h <= 0

    def inner(self, margin: int) -> Rect:
        """The rectangle inside a margin.

        margin: the cells left out on each side.
        returns: the inner rectangle (empty when the margin takes all).
        """
        return Rect(
            self.x + margin,
            self.y + margin,
            max(0, self.w - 2 * margin),
            max(0, self.h - 2 * margin),
        )

    def intersect(self, o: Rect) -> Rect:
        """The cells both rectangles hold.

        o: the other rectangle.
        returns: the intersection (width or height 0 when none).
        """
        var x0 = max(self.x, o.x)
        var y0 = max(self.y, o.y)
        var x1 = min(self.x + self.w, o.x + o.w)
        var y1 = min(self.y + self.h, o.y + o.h)
        return Rect(x0, y0, max(0, x1 - x0), max(0, y1 - y0))

@copy
class Size:
    """A part's size along a split.

    kind: 0 fixed cells, 1 percent, 2 a fraction (a weight).
    n: the cells, the percent, or the weight.
    """
    kind: int
    n: int

def fixed(n: int) -> Size:
    """A part of n cells (less when the space is short).

    n: the cells.
    returns: the size.
    """
    return Size(0, n)

def percent(p: int) -> Size:
    """A part of p percent of the space split.

    p: the percent.
    returns: the size.
    """
    return Size(1, p)

def fraction(k: int) -> Size:
    """A share of the space the fixed and percent parts leave: k over the
    sum of the fractions' weights.

    k: the weight.
    returns: the size.
    """
    return Size(2, k)

def split_lengths(total: int, sizes: list[Size], gap: int = 0) -> list[int]:
    """The lengths of the parts of a split.

    The fixed and percent parts first, in order, each cut to what is
    left; then the fractions share the rest by weight, the cells a
    division leaves going to the first fractions.

    total: the cells to split.
    sizes: the parts' sizes.
    gap: the cells between two parts.
    returns: one length per part.
    """
    var n = len(sizes)
    var out: list[int] = []
    var left = max(0, total - gap * max(0, n - 1))
    var weights = 0
    for s in sizes:
        var l = 0
        if s.kind == 0:
            l = min(max(0, s.n), left)
        elif s.kind == 1:
            l = min(max(0, total * s.n / 100), left)
        else:
            weights += max(0, s.n)
        left -= l
        out.append(l)
    if weights > 0:
        var share = left
        var given = 0
        for i in range(n):
            if sizes[i].kind == 2:
                var l = share * max(0, sizes[i].n) / weights
                out[i] = l
                given += l
        var extra = share - given
        for i in range(n):
            if extra > 0 and sizes[i].kind == 2 and sizes[i].n > 0:
                out[i] = out[i] + 1
                extra -= 1
    return out

def split_rows(r: Rect, sizes: list[Size], gap: int = 0) -> list[Rect]:
    """A rectangle cut into parts stacked top to bottom.

    r: the rectangle.
    sizes: the parts' heights.
    gap: the rows between two parts.
    returns: the parts, top first.
    """
    var out: list[Rect] = []
    var y = r.y
    for l in split_lengths(r.h, sizes, gap):
        out.append(Rect(r.x, y, r.w, l))
        y += l + gap
    return out

def split_cols(r: Rect, sizes: list[Size], gap: int = 0) -> list[Rect]:
    """A rectangle cut into parts side by side.

    r: the rectangle.
    sizes: the parts' widths.
    gap: the columns between two parts.
    returns: the parts, left first.
    """
    var out: list[Rect] = []
    var x = r.x
    for l in split_lengths(r.w, sizes, gap):
        out.append(Rect(x, r.y, l, r.h))
        x += l + gap
    return out
