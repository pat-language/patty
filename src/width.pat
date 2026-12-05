"""patty.width: text cut into grapheme clusters, and the cells each takes.

A cluster is what a terminal draws in one place: a character with the
marks that combine with it (`e` + U+0301), an emoji with its modifiers
and the characters a zero-width joiner adds (a family), a pair of
regional indicators (a flag), CR LF. Its width is its first character's:
2 for the East Asian wide characters and the emoji shown as pictures, 1
for the others; a variation selector 16 (U+FE0F) makes a text-style
emoji (U+2764) 2 cells wide, and a flag takes 2.

The rules are those of Unicode's extended grapheme clusters, simplified:
no Prepend characters, and any character after a zero-width joiner
joins. The ranges come from tools/gen_width.py (src/unitable.pat).
"""

from unitable import ZERO, WIDE

def __in_ranges(table: list[int], cp: int) -> bool:
    """Whether a code point is in a table of ranges (binary search).

    table: the ranges' first and last code points, in order.
    cp: the code point.
    returns: true when inside a range.
    """
    var lo = 0
    var hi = len(table) / 2 - 1
    while lo <= hi:
        var mid = (lo + hi) / 2
        if cp < table[2 * mid]:
            hi = mid - 1
        elif cp > table[2 * mid + 1]:
            lo = mid + 1
        else:
            return true
    return false

def is_zero_width(cp: int) -> bool:
    """Whether a code point takes no cell and joins the cluster before it
    (a combining mark, a joiner, a variation selector, an emoji modifier).

    cp: the code point.
    returns: true for those.
    """
    return cp >= 0x300 and __in_ranges(ZERO, cp)

def char_width(cp: int) -> int:
    """The cells a code point takes alone.

    cp: the code point.
    returns: 0 for a control character or a zero-width one, 2 for a wide
    one, 1 otherwise.
    """
    if cp < 0x20:
        return 0
    if cp < 0x7F:
        return 1
    if cp < 0xA0:
        return 0
    if cp < 0x300:
        return 1
    if __in_ranges(ZERO, cp):
        return 0
    if cp >= 0x1100 and __in_ranges(WIDE, cp):
        return 2
    return 1

def __is_ri(cp: int) -> bool:
    """Whether a code point is a regional indicator (half a flag).

    cp: the code point.
    returns: true for U+1F1E6 to U+1F1FF.
    """
    return cp >= 0x1F1E6 and cp <= 0x1F1FF

def graphemes(s: str) -> list[str]:
    """The grapheme clusters of a text, in order.

    s: the text.
    returns: the clusters (their concatenation is s).
    """
    var out: list[str] = []
    if s.byte_len() == len(s):
        # ASCII: one cluster per character, CR LF excepted
        var prev = ' '
        for c in s:
            if c == '\n' and prev == '\r' and len(out) > 0:
                out[len(out) - 1] = "\r\n"
            else:
                out.append(str(c))
            prev = c
        return out
    var cur = ""
    var prev_cp = -1
    var ri = 0
    for c in s:
        var cp = int(c)
        if cur != "":
            var join = false
            if is_zero_width(cp):
                join = true
            elif prev_cp == 0x200D and cp >= 0x80:
                join = true
            elif __is_ri(cp) and ri == 1:
                join = true
            elif prev_cp == 13 and cp == 10:
                join = true
            if join:
                cur = cur + str(c)
                prev_cp = cp
                if __is_ri(cp):
                    ri += 1
                continue
            out.append(cur)
        cur = str(c)
        prev_cp = cp
        ri = 1 if __is_ri(cp) else 0
    if cur != "":
        out.append(cur)
    return out

def grapheme_width(g: str) -> int:
    """The cells a grapheme cluster takes.

    g: the cluster.
    returns: its first character's width, 2 for a flag or an emoji
    asking for its picture form (U+FE0F); 0 for a control character and
    for a cluster of marks alone.
    """
    if len(g) == 0:
        return 0
    var first = int(g[0])
    var w = char_width(first)
    if len(g) == 1 or w == 0:
        return w
    if w == 1:
        if __is_ri(first):
            return 2
        for c in g:
            if int(c) == 0xFE0F:
                return 2
    return w

def text_width(s: str) -> int:
    """The cells a text takes on one line.

    s: the text.
    returns: the sum of its clusters' widths.
    """
    if s.byte_len() == len(s):
        var n = 0
        for c in s:
            if c >= ' ' and c < '':
                n += 1
        return n
    var n = 0
    for g in graphemes(s):
        n += grapheme_width(g)
    return n

def truncate(s: str, width: int) -> str:
    """The longest start of a text that fits in some cells.

    s: the text.
    width: the cells.
    returns: the clusters that fit, whole.
    """
    var used = 0
    var parts: list[str] = []
    for g in graphemes(s):
        var w = grapheme_width(g)
        if used + w > width:
            break
        used += w
        parts.append(g)
    return "".join(parts)
