"""patty.input: legacy keys, xterm modifiers, the kitty keyboard protocol,
SGR and X10 mouse reports, bracketed paste, focus, sequences cut between
reads."""

from patty.input import Parser, Event

def __parse(s: str) -> list[str]:
    """The events of a text of bytes, as their short forms, the bytes taken
    as complete.

    s: the bytes.
    returns: the events' texts.
    """
    var p = Parser()
    p.feed_str(s)
    var out: list[str] = []
    for e in p.parse(true):
        out.append(str(e))
    return out

def test_legacy_keys():
    """Characters, control keys, alt as an ESC prefix."""
    assert __parse("aZ é") == ["key a", "key Z", "key space", "key é"]
    assert __parse("\x03\x1a\r\t\x08") == ["key ctrl+c", "key ctrl+z", "key enter", "key tab", "key backspace", "key backspace"]
    # NUL (ctrl+space) cannot sit in a pat string: fed as a byte
    var p = Parser()
    p.feed([0])
    assert str(p.parse(true)[0]) == "key ctrl+space"
    assert __parse("\x1bx\x1b") == ["key alt+x", "key alt+backspace"]
    assert __parse("\x1c\x1d\x1f") == ["key ctrl+\\", "key ctrl+]", "key ctrl+_"]
    assert __parse("日") == ["key 日"]

def test_legacy_sequences():
    """Arrows, the editing keys, function keys, xterm's modifiers."""
    assert __parse("\x1b[A\x1b[B\x1b[C\x1b[D") == ["key up", "key down", "key right", "key left"]
    assert __parse("\x1bOA\x1bOP\x1bOS") == ["key up", "key f1", "key f4"]
    assert __parse("\x1b[H\x1b[F\x1b[1~\x1b[4~") == ["key home", "key end", "key home", "key end"]
    assert __parse("\x1b[2~\x1b[3~\x1b[5~\x1b[6~") == ["key insert", "key delete", "key pageup", "key pagedown"]
    assert __parse("\x1b[15~\x1b[24~") == ["key f5", "key f12"]
    assert __parse("\x1b[1;5C\x1b[1;2A\x1b[1;3D\x1b[1;6H") == ["key ctrl+right", "key shift+up", "key alt+left", "key ctrl+shift+home"]
    assert __parse("\x1b[3;5~\x1b[1;2P") == ["key ctrl+delete", "key shift+f1"]
    assert __parse("\x1b[Z") == ["key shift+tab"]

def test_kitty_keys():
    """The kitty keyboard protocol: codes, modifiers, event types, text."""
    assert __parse("\x1b[97u") == ["key a"]
    assert __parse("\x1b[97;5u") == ["key ctrl+a"]
    assert __parse("\x1b[97:65;2u") == ["key shift+a \"A\""]
    assert __parse("\x1b[27u\x1b[13u\x1b[9;2u\x1b[127;5u") == ["key esc", "key enter", "key shift+tab", "key ctrl+backspace"]
    assert __parse("\x1b[97;1:2u\x1b[97;1:3u") == ["key a repeat", "key a release"]
    assert __parse("\x1b[1;1:3A\x1b[3;5:2~") == ["key up release", "key ctrl+delete repeat"]
    assert __parse("\x1b[57399u\x1b[57414u\x1b[57376u\x1b[57441;2u") == ["key 0", "key enter", "key f13", "key shift+left_shift"]
    assert __parse("\x1b[97;1;228u") == ["key a \"ä\""]
    assert __parse("\x1b[32;5u") == ["key ctrl+space"]
    # caps lock (64) and num lock (128) are left out of the modifiers
    assert __parse("\x1b[97;69u") == ["key ctrl+a"]

def test_mouse():
    """SGR reports (presses, releases, drags, moves, wheels, modifiers) and
    the X10 form."""
    assert __parse("\x1b[<0;4;5M\x1b[<0;4;5m") == ["mouse press left 3,4", "mouse release left 3,4"]
    assert __parse("\x1b[<2;1;1M\x1b[<32;10;3M\x1b[<35;11;3M") == ["mouse press right 0,0", "mouse drag left 9,2", "mouse move none 10,2"]
    assert __parse("\x1b[<64;5;5M\x1b[<65;5;5M\x1b[<80;2;3M") == ["mouse press wheel_up 4,4", "mouse press wheel_down 4,4", "mouse press ctrl+wheel_up 1,2"]
    assert __parse("\x1b[<4;200;100M") == ["mouse press shift+left 199,99"]
    assert __parse("\x1b[M #$") == ["mouse press left 2,3"]

def test_paste_and_focus():
    """A bracketed paste (keys inside it are text), focus changes,
    terminal answers."""
    assert __parse("\x1b[200~hi\x1b[Athere\r\nx\x1b[201~q") == ["paste \"hi\\x1b[Athere\\nx\"", "key q"]
    assert __parse("\x1b[I\x1b[O") == ["focus in", "focus out"]
    assert __parse("\x1b[?1u\x1b[?62;22c") == ["kitty 1", "da"]
    # an OSC answer is skipped
    assert __parse("\x1b]11;rgb:0000/0000/0000\x07a") == ["key a"]

def test_split_reads():
    """A sequence or a character cut between reads waits for the rest; a
    lone ESC is Escape once the bytes stop; a paste waits for its end."""
    var p = Parser()
    p.feed_str("a\x1b[1;")
    var e1 = p.parse(false)
    assert len(e1) == 1 and str(e1[0]) == "key a"
    assert p.pending()
    p.feed_str("5A")
    var e2 = p.parse(false)
    assert len(e2) == 1 and str(e2[0]) == "key ctrl+up"
    assert not p.pending()
    p.feed([0xC3])
    assert len(p.parse(false)) == 0
    p.feed([0xA9])
    assert str(p.parse(false)[0]) == "key é"
    p.feed_str("\x1b")
    assert len(p.parse(false)) == 0
    var e3 = p.parse(true)
    assert len(e3) == 1 and str(e3[0]) == "key esc"
    p.feed_str("\x1b[200~ab")
    assert len(p.parse(true)) == 0
    p.feed_str("c\x1b[20")
    assert len(p.parse(true)) == 0
    p.feed_str("1~")
    var e4 = p.parse(true)
    assert len(e4) == 1 and e4[0].text == "abc"

def test_event_fields():
    """An event's fields and its spec."""
    var e = __first("\x1b[1;7B")
    assert e.kind == "key" and e.key == "down" and e.spec() == "ctrl+alt+down"
    var m = __first("\x1b[<1;3;2M")
    assert m.kind == "mouse" and m.button == "middle" and m.x == 2 and m.y == 1

def __first(s: str) -> Event:
    """The first event of some bytes.

    s: the bytes.
    returns: the event.
    """
    var p = Parser()
    p.feed_str(s)
    return p.parse(true)[0]

def test_raw_and_via():
    """Each event keeps the bytes it came as, and how: legacy, kitty, SGR."""
    var p = Parser()
    p.feed_str("a\x1b[1;5A\x1b[97;5u\x1b[<0;1;1M\x1b[1;1:3B")
    var es = p.parse(true)
    assert es[0].raw == "a" and es[0].via == "legacy"
    assert es[1].raw == "\\x1b[1;5A" and es[1].via == "legacy"
    assert es[2].raw == "\\x1b[97;5u" and es[2].via == "kitty"
    assert es[3].raw == "\\x1b[<0;1;1M" and es[3].via == "sgr"
    assert es[4].via == "kitty"
    # xterm's modifyOtherKeys (tmux's extended keys)
    var q = Parser()
    q.feed_str("\x1b[27;6;65~\x1b[27;5;9~")
    var xs = q.parse(true)
    assert str(xs[0]) == "key ctrl+shift+A" and xs[0].via == "xterm"
    assert str(xs[1]) == "key ctrl+tab"
