"""patty.width and patty.layout: grapheme clusters, their widths, splits."""

from patty.width import graphemes, grapheme_width, text_width, truncate
from patty.layout import Rect, fixed, fraction, percent, split_cols, split_rows, split_lengths

def test_ascii():
    """ASCII text: a cluster per character, CR LF one."""
    assert graphemes("ab") == ["a", "b"]
    assert graphemes("a\r\nb") == ["a", "\r\n", "b"]
    assert text_width("hello") == 5

def test_wide_and_combining():
    """CJK and emoji take 2 cells, combining marks join and take none."""
    assert graphemes("éx") == ["é", "x"]
    assert grapheme_width("é") == 1
    assert text_width("日本語") == 6
    assert grapheme_width("😀") == 2
    assert text_width("a😀b") == 4
    # a family: emoji joined by U+200D, one cluster of 2 cells
    var fam = "👨‍👩‍👧"
    assert len(graphemes(fam)) == 1
    assert grapheme_width(fam) == 2
    # a skin tone modifier joins its emoji
    assert len(graphemes("👍🏽")) == 1
    # a flag: two regional indicators; three make a flag and a half
    assert graphemes("🇫🇷🇩") == ["🇫🇷", "🇩"]
    assert grapheme_width("🇫🇷") == 2
    # U+2764 alone is text style (1 cell), with U+FE0F a picture (2)
    assert grapheme_width("❤") == 1
    assert grapheme_width("❤️") == 2
    assert text_width("Ａ") == 2
    assert truncate("日本語", 5) == "日本"

def test_split():
    """Fixed, percent and fraction parts of a split."""
    assert split_lengths(80, [fixed(20), fraction(1)]) == [20, 60]
    assert split_lengths(10, [fraction(1), fraction(1), fraction(1)]) == [4, 3, 3]
    assert split_lengths(100, [percent(25), fraction(1), fixed(10)]) == [25, 65, 10]
    assert split_lengths(5, [fixed(4), fixed(4)]) == [4, 1]
    var r = split_cols(Rect(0, 0, 80, 24), [fixed(20), fraction(1)], 1)
    assert r[0] == Rect(0, 0, 20, 24)
    assert r[1] == Rect(21, 0, 59, 24)
    var v = split_rows(Rect(2, 1, 10, 10), [fixed(3), fraction(2), fraction(1)])
    assert v[1] == Rect(2, 4, 10, 5)
    assert v[2] == Rect(2, 9, 10, 2)
