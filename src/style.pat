"""patty.style: colors, text attributes and the style of a cell.

A color is an `int`: `DEFAULT` (-1) is the terminal's own, 0 to 255 an
entry of the 256-color palette (0-7 the basic colors, 8-15 their bright
forms), and `rgb(r, g, b)` a true color. On a terminal without true
color, a true color is shown as the nearest palette entry (`nearest_256`).

    Style(fg = rgb(255, 160, 0), attrs = BOLD | UNDERLINE)
"""

DEFAULT = -1
BLACK = 0
RED = 1
GREEN = 2
YELLOW = 3
BLUE = 4
MAGENTA = 5
CYAN = 6
WHITE = 7
GRAY = 8
BRIGHT_RED = 9
BRIGHT_GREEN = 10
BRIGHT_YELLOW = 11
BRIGHT_BLUE = 12
BRIGHT_MAGENTA = 13
BRIGHT_CYAN = 14
BRIGHT_WHITE = 15

BOLD = 1
DIM = 2
ITALIC = 4
UNDERLINE = 8
BLINK = 16
REVERSE = 32
STRIKE = 64

# the bit that marks a true color
private RGB_BIT = 16777216

@copy
class Style:
    """How a cell is drawn.

    fg: the text's color (`DEFAULT`, a palette index, or `rgb(...)`).
    bg: the background's color.
    attrs: the attributes, an `|` of `BOLD`, `DIM`, `ITALIC`, `UNDERLINE`,
    `BLINK`, `REVERSE`, `STRIKE`.
    """
    fg: int = -1
    bg: int = -1
    attrs: int = 0

    def with_fg(self, c: int) -> Style:
        """This style with another text color.

        c: the color.
        returns: the style.
        """
        return Style(c, self.bg, self.attrs)

    def with_bg(self, c: int) -> Style:
        """This style with another background.

        c: the color.
        returns: the style.
        """
        return Style(self.fg, c, self.attrs)

    def with_attrs(self, attrs: int) -> Style:
        """This style with more attributes.

        attrs: the attributes to add.
        returns: the style.
        """
        return Style(self.fg, self.bg, self.attrs | attrs)

def rgb(r: int, g: int, b: int) -> int:
    """A true color.

    r: red, 0 to 255.
    g: green.
    b: blue.
    returns: the color.
    """
    return RGB_BIT | ((r & 255) << 16) | ((g & 255) << 8) | (b & 255)

def is_rgb(c: int) -> bool:
    """Whether a color is a true color.

    c: the color.
    returns: true for `rgb(...)`.
    """
    return c >= RGB_BIT

def __level(v: int) -> int:
    """The nearest of the 6 levels of the palette's color cube.

    v: a channel, 0 to 255.
    returns: the level, 0 to 5.
    """
    if v < 48:
        return 0
    if v < 115:
        return 1
    return (v - 35) / 40

def nearest_256(c: int) -> int:
    """The palette entry nearest to a true color (the 6x6x6 cube or the
    gray ramp, whichever is closer); any other color as it is.

    c: the color.
    returns: a palette index, or `c` itself.
    """
    if c < RGB_BIT:
        return c
    var r = (c >> 16) & 255
    var g = (c >> 8) & 255
    var b = c & 255
    var lv = [0, 95, 135, 175, 215, 255]
    var ri = __level(r)
    var gi = __level(g)
    var bi = __level(b)
    var cr = lv[ri]
    var cg = lv[gi]
    var cb = lv[bi]
    var d_cube = (cr - r) * (cr - r) + (cg - g) * (cg - g) + (cb - b) * (cb - b)
    var avg = (r + g + b) / 3
    var gray_i = 23 if avg > 238 else (0 if avg < 8 else (avg - 8) / 10)
    var gv = 8 + gray_i * 10
    var d_gray = (gv - r) * (gv - r) + (gv - g) * (gv - g) + (gv - b) * (gv - b)
    if d_gray < d_cube:
        return 232 + gray_i
    return 16 + 36 * ri + 6 * gi + bi

def sgr_color(c: int, background: bool, truecolor: bool) -> str:
    """The SGR parameters that select a color.

    c: the color.
    background: the background's (else the text's).
    truecolor: whether the terminal shows true colors (else the nearest
    palette entry).
    returns: the parameters, such as `38;2;255;160;0` or `44`.
    """
    var base = 40 if background else 30
    if c < 0:
        return str(base + 9)
    var col = c if truecolor else nearest_256(c)
    if col >= RGB_BIT:
        return f"{base + 8};2;{(col >> 16) & 255};{(col >> 8) & 255};{col & 255}"
    if col < 8:
        return str(base + col)
    if col < 16:
        return str(base + 60 + col - 8)
    return f"{base + 8};5;{col}"

def sgr_attrs(attrs: int) -> str:
    """The SGR parameters of a set of attributes.

    attrs: the attributes.
    returns: the parameters joined by `;` ("" for none).
    """
    var codes: list[str] = []
    if attrs & BOLD != 0:
        codes.append("1")
    if attrs & DIM != 0:
        codes.append("2")
    if attrs & ITALIC != 0:
        codes.append("3")
    if attrs & UNDERLINE != 0:
        codes.append("4")
    if attrs & BLINK != 0:
        codes.append("5")
    if attrs & REVERSE != 0:
        codes.append("7")
    if attrs & STRIKE != 0:
        codes.append("9")
    return ";".join(codes)
