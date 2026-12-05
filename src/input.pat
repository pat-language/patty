"""patty.input: the events a terminal sends, parsed from its bytes.

`Parser` takes the bytes read from the terminal as they come and gives
the events they complete: keys (legacy sequences, xterm's modifiers, and
the kitty keyboard protocol's `CSI ... u`), SGR mouse reports (mode
1006, and the older X10 form), bracketed pastes (mode 2004), focus
changes (mode 1004), and the terminal's answers to patty's queries (the
kitty protocol's flags, the primary device attributes). A sequence cut
between two reads waits for its end; a lone ESC is the Escape key once
the bytes stop (`parse(true)`).

An `Event` prints in a short form the tests compare:

    key ctrl+c
    key shift+a "A"
    key up release
    mouse press left 3,4
    mouse press ctrl+wheel_up 10,2
    paste "two\\nlines"
    resize 80x24
    focus in
"""

SHIFT = 1
ALT = 2
CTRL = 4
SUPER = 8
HYPER = 16
META = 32

@clone
class Event:
    """Something the terminal sent.

    kind: "key", "mouse", "paste", "resize", "focus", "blur", and the
    answers patty reads itself: "kitty" (the protocol's flags in x), "da"
    (the device attributes).
    key: a key's name: the character it types ("a", "A", "é", "?"),
    or "space", "enter", "tab", "backspace", "esc", "up", "down", "left",
    "right", "home", "end", "pageup", "pagedown", "insert", "delete",
    "f1" to "f35", "menu", ...
    mods: the modifiers held, an `|` of `SHIFT`, `ALT`, `CTRL`, `SUPER`,
    `HYPER`, `META`.
    text: what a key types ("" for none), or a paste's text.
    x: a mouse event's column (0 first), or a resize's width.
    y: a mouse event's row, or a resize's height.
    button: a mouse event's button: "left", "middle", "right", "none"
    (a move), "wheel_up", "wheel_down", "wheel_left", "wheel_right",
    "back", "forward".
    action: "press", "repeat" or "release" for a key (the last two only
    with the kitty protocol); "press", "release", "drag" or "move" for
    the mouse.
    via: how it came: "legacy" (a character, a control byte, a VT or
    xterm sequence), "kitty" (the kitty keyboard protocol) or "xterm"
    (xterm's modifyOtherKeys, `CSI 27;m;c~`) for a key, "sgr" or "x10"
    for the mouse, "bracketed" for a paste.
    raw: the bytes it came as, control bytes escaped (`\\x1b[1;5A`).
    """
    kind: str
    key: str = ""
    mods: int = 0
    text: str = ""
    x: int = 0
    y: int = 0
    button: str = ""
    action: str = "press"
    via: str = ""
    raw: str = ""

    def spec(self) -> str:
        """A key's name with its modifiers, as `Terminal.key` matches
        them: "ctrl+alt+shift+super+name", in that order.

        returns: the key's spec ("" for another kind).
        """
        if self.kind != "key":
            return ""
        return mods_prefix(self.mods) + self.key

    @trait(Display)
    def fmt(self) -> str:
        """The event in short form (the module's docstring).

        returns: the text.
        """
        match self.kind:
            case "key":
                var s = "key " + self.spec()
                if self.action != "press":
                    s = s + " " + self.action
                if self.text != "" and self.text != self.key and not (self.key == "space" and self.text == " "):
                    s = s + " " + quoted(self.text)
                return s
            case "mouse":
                return f"mouse {self.action} {mods_prefix(self.mods)}{self.button} {self.x},{self.y}"
            case "paste":
                return "paste " + quoted(self.text)
            case "resize":
                return f"resize {self.x}x{self.y}"
            case "focus":
                return "focus in"
            case "blur":
                return "focus out"
            case "kitty":
                return f"kitty {self.x}"
            case _:
                return self.kind

def quoted(s: str) -> str:
    """A text in double quotes, its newlines, tabs, quotes, backslashes
    and other control characters escaped.

    s: the text.
    returns: the quoted text.
    """
    var parts: list[str] = ["\""]
    for c in s:
        if c == '\n':
            parts.append("\\n")
        elif c == '\t':
            parts.append("\\t")
        elif c == '\r':
            parts.append("\\r")
        elif c == '"':
            parts.append("\\\"")
        elif c == '\\':
            parts.append("\\\\")
        elif int(c) < 32 or int(c) == 127:
            parts.append(f"\\x{int(c):02x}")
        else:
            parts.append(str(c))
    parts.append("\"")
    return "".join(parts)

def escaped(s: str) -> str:
    """A text with its control characters escaped: ESC as `\\x1b`, the
    others as `\\xNN`, a backslash as `\\\\`.

    s: the text.
    returns: the escaped text.
    """
    var parts: list[str] = []
    for c in s:
        if int(c) < 32 or int(c) == 127:
            parts.append(f"\\x{int(c):02x}")
        elif c == '\\':
            parts.append("\\\\")
        else:
            parts.append(str(c))
    return "".join(parts)

def mods_prefix(mods: int) -> str:
    """The modifiers as a spec's prefix.

    mods: the modifiers.
    returns: such as "ctrl+shift+" ("" for none).
    """
    var s = ""
    if mods & CTRL != 0:
        s = s + "ctrl+"
    if mods & ALT != 0:
        s = s + "alt+"
    if mods & SHIFT != 0:
        s = s + "shift+"
    if mods & SUPER != 0:
        s = s + "super+"
    if mods & HYPER != 0:
        s = s + "hyper+"
    if mods & META != 0:
        s = s + "meta+"
    return s

def key_event(name: str, mods: int = 0, text: str = "") -> Event:
    """A key event.

    name: the key's name.
    mods: the modifiers.
    text: what it types.
    returns: the event.
    """
    return Event("key", key = name, mods = mods, text = text)

def str_bytes(s: str) -> list[int]:
    """A text's UTF-8 bytes.

    s: the text.
    returns: its bytes.
    """
    var out: list[int] = []
    for i in range(s.byte_len()):
        out.append(int(s.byte(i)))
    return out

def __utf8_len(b: int) -> int:
    """The length of a UTF-8 sequence from its first byte.

    b: the byte.
    returns: 1 to 4 (1 for a byte that cannot start one).
    """
    if b < 0xC0:
        return 1
    if b < 0xE0:
        return 2
    if b < 0xF0:
        return 3
    if b < 0xF8:
        return 4
    return 1

def decode_utf8(bs: list[int], i: int, j: int) -> str:
    """Bytes as text; a malformed sequence is U+FFFD.

    bs: the bytes.
    i: the first.
    j: the one after the last.
    returns: the text.
    """
    var parts: list[str] = []
    var k = i
    while k < j:
        var b = bs[k]
        var n = __utf8_len(b)
        if b < 0x80:
            parts.append(str(char(b)))
            k += 1
            continue
        if n == 1 or k + n > j:
            parts.append("�")
            k += 1
            continue
        var cp = b & (0x7F >> n)
        var ok = true
        for m in range(1, n):
            var c = bs[k + m]
            if c & 0xC0 != 0x80:
                ok = false
            cp = (cp << 6) | (c & 0x3F)
        if not ok or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF):
            parts.append("�")
            k += 1
            continue
        parts.append(str(char(cp)))
        k += n
    return "".join(parts)

def __num(s: str, default: int) -> int:
    """A decimal field of a sequence.

    s: the field.
    default: its value when empty or not a number.
    returns: the number.
    """
    if s == "":
        return default
    return s.parse_int().unwrap_or(default)

def __tilde_name(n: int) -> str:
    """The key of a `CSI n ~` sequence.

    n: the number.
    returns: its name ("" for an unknown one).
    """
    match n:
        case 1:
            return "home"
        case 2:
            return "insert"
        case 3:
            return "delete"
        case 4:
            return "end"
        case 5:
            return "pageup"
        case 6:
            return "pagedown"
        case 7:
            return "home"
        case 8:
            return "end"
        case 11:
            return "f1"
        case 12:
            return "f2"
        case 13:
            return "f3"
        case 14:
            return "f4"
        case 15:
            return "f5"
        case 17:
            return "f6"
        case 18:
            return "f7"
        case 19:
            return "f8"
        case 20:
            return "f9"
        case 21:
            return "f10"
        case 23:
            return "f11"
        case 24:
            return "f12"
        case 29:
            return "menu"
        case 57427:
            return "begin"
        case _:
            return ""

def __letter_name(c: char) -> str:
    """The key of a `CSI 1;m X` or `SS3 X` sequence.

    c: the final character.
    returns: its name ("" for an unknown one).
    """
    match c:
        case 'A':
            return "up"
        case 'B':
            return "down"
        case 'C':
            return "right"
        case 'D':
            return "left"
        case 'H':
            return "home"
        case 'F':
            return "end"
        case 'E':
            return "begin"
        case 'P':
            return "f1"
        case 'Q':
            return "f2"
        case 'R':
            return "f3"
        case 'S':
            return "f4"
        case _:
            return ""

def __kitty_name(code: int) -> str:
    """The name of a kitty key code beyond the characters.

    code: the code (the protocol's table: 57344 and up, and the control
    keys).
    returns: its name ("" when it is a character).
    """
    match code:
        case 27:
            return "esc"
        case 13:
            return "enter"
        case 9:
            return "tab"
        case 127:
            return "backspace"
        case 8:
            return "backspace"
        case 32:
            return "space"
        case 57358:
            return "caps_lock"
        case 57359:
            return "scroll_lock"
        case 57360:
            return "num_lock"
        case 57361:
            return "print_screen"
        case 57362:
            return "pause"
        case 57363:
            return "menu"
        case 57409:
            return "."
        case 57410:
            return "/"
        case 57411:
            return "*"
        case 57412:
            return "-"
        case 57413:
            return "+"
        case 57414:
            return "enter"
        case 57415:
            return "="
        case 57416:
            return ","
        case 57417:
            return "left"
        case 57418:
            return "right"
        case 57419:
            return "up"
        case 57420:
            return "down"
        case 57421:
            return "pageup"
        case 57422:
            return "pagedown"
        case 57423:
            return "home"
        case 57424:
            return "end"
        case 57425:
            return "insert"
        case 57426:
            return "delete"
        case 57427:
            return "begin"
        case 57441:
            return "left_shift"
        case 57442:
            return "left_ctrl"
        case 57443:
            return "left_alt"
        case 57444:
            return "left_super"
        case 57447:
            return "right_shift"
        case 57448:
            return "right_ctrl"
        case 57449:
            return "right_alt"
        case 57450:
            return "right_super"
        case _:
            if code >= 57376 and code <= 57398:
                return f"f{code - 57376 + 13}"
            if code >= 57399 and code <= 57408:
                return str(code - 57399)
            if code >= 57344 and code < 63744:
                return f"key{code}"
            return ""

def __mods_action(field: str) -> (int, str):
    """A modifiers field `m[:event]`: the modifiers (m - 1, the lock
    keys left out) and the action.

    field: the field.
    returns: the modifiers and "press", "repeat" or "release".
    """
    var sub = field.split(":")
    var m = max(0, __num(sub[0], 1) - 1) & 63
    var action = "press"
    if len(sub) > 1:
        var e = __num(sub[1], 1)
        if e == 2:
            action = "repeat"
        elif e == 3:
            action = "release"
    return (m, action)

class Parser:
    """The bytes read so far that complete no event yet, and the state of
    a paste being read.

    buf: the pending bytes.
    pasting: whether a bracketed paste has begun (its bytes are pending
    until its end marker).
    """
    buf: list[int] = []
    pasting: bool = false

    def feed(var self, data: list[int]):
        """Add bytes read from the terminal.

        data: the bytes.
        """
        for b in data:
            self.buf.append(b)

    def feed_str(var self, s: str):
        """Add a text's bytes (tests write sequences as text).

        s: the bytes, as UTF-8 text.
        """
        for i in range(s.byte_len()):
            self.buf.append(int(s.byte(i)))

    def pending(self) -> bool:
        """Whether bytes wait for the rest of their sequence.

        returns: true when some do.
        """
        return len(self.buf) > 0

    def parse(var self, flush: bool) -> list[Event]:
        """The events the pending bytes complete, those bytes taken.

        flush: the bytes have stopped coming: a lone ESC is the Escape key
        and a sequence cut short is taken as keys (a paste still waits for
        its end).
        returns: the events, in order.
        """
        var out: list[Event] = []
        var i = 0
        var n = len(self.buf)
        while i < n:
            if self.pasting:
                var end = self.__find_paste_end(i)
                if end < 0:
                    break
                var raw = decode_utf8(self.buf, i, end)
                var t = raw.replace("\r\n", "\n").replace("\r", "\n")
                out.append(
                    Event("paste", text = t, via = "bracketed", raw = escaped("\x1b[200~" + raw + "\x1b[201~")),
                )
                self.pasting = false
                i = end + 6
                continue
            var used = 0
            var before = len(out)
            if self.buf[i] == 0x1B:
                used = self.__escape(i, flush, out)
            else:
                used = self.__plain(i, flush, 0, out)
            if used == 0:
                break
            if len(out) > before:
                var raw = escaped(decode_utf8(self.buf, i, i + used))
                for k in range(before, len(out)):
                    out[k].raw = raw
                    if out[k].via == "":
                        out[k].via = "legacy"
            i += used
        var rest: list[int] = []
        for k in range(i, n):
            rest.append(self.buf[k])
        self.buf = rest
        return out

    def __find_paste_end(self, i: int) -> int:
        """Where a paste's end marker (`ESC [ 2 0 1 ~`) starts.

        i: where to look from.
        returns: its index, -1 when it has not come yet.
        """
        var n = len(self.buf)
        var k = i
        while k + 5 < n:
            if self.buf[k] == 0x1B and self.buf[k + 1] == 0x5B and self.buf[k + 2] == 0x32 and self.buf[k + 3] == 0x30 and self.buf[k + 4] == 0x31 and self.buf[k + 5] == 0x7E:
                return k
            k += 1
        return -1

    def __plain(self, i: int, flush: bool, mods: int, out: var list[Event]) -> int:
        """A key that is not an escape sequence: a control character or a
        UTF-8 character.

        i: its first byte's index.
        flush: whether the bytes have stopped (a cut character is U+FFFD).
        mods: modifiers already read (ALT after an ESC).
        out: the events, the key appended.
        returns: the bytes taken, 0 when the character is incomplete.
        """
        var b = self.buf[i]
        if b < 0x20 or b == 0x7F:
            match b:
                case 0:
                    out.append(key_event("space", mods | CTRL))
                case 9:
                    out.append(key_event("tab", mods))
                case 13:
                    out.append(key_event("enter", mods))
                case 8:
                    out.append(key_event("backspace", mods))
                case 127:
                    out.append(key_event("backspace", mods))
                case 0x1B:
                    out.append(key_event("esc", mods))
                case 0x1C:
                    out.append(key_event("\\", mods | CTRL))
                case 0x1D:
                    out.append(key_event("]", mods | CTRL))
                case 0x1E:
                    out.append(key_event("^", mods | CTRL))
                case 0x1F:
                    out.append(key_event("_", mods | CTRL))
                case _:
                    out.append(key_event(str(char(b + 96)), mods | CTRL))
            return 1
        var n = __utf8_len(b)
        if i + n > len(self.buf):
            if not flush:
                return 0
            n = len(self.buf) - i
        var t = decode_utf8(self.buf, i, i + n)
        if t == " ":
            out.append(key_event("space", mods, " "))
        else:
            out.append(key_event(t, mods, "" if mods & ALT != 0 else t))
        return n

    def __escape(var self, i: int, flush: bool, out: var list[Event]) -> int:
        """A sequence that starts with ESC.

        i: the ESC's index.
        flush: whether the bytes have stopped.
        out: the events, the sequence's appended.
        returns: the bytes taken, 0 when the sequence is incomplete.
        """
        var n = len(self.buf)
        if i + 1 >= n:
            if flush:
                out.append(key_event("esc"))
                return 1
            return 0
        var c = self.buf[i + 1]
        if c == 0x5B:
            return self.__csi(i, flush, out)
        if c == 0x4F:
            # SS3: the application keypad's arrows, F1 to F4
            if i + 2 >= n:
                if flush:
                    out.append(key_event("O", ALT))
                    return 2
                return 0
            var name = __letter_name(char(self.buf[i + 2]))
            if name != "":
                out.append(key_event(name))
            return 3
        if c == 0x5D or c == 0x50 or c == 0x5F or c == 0x5E:
            # OSC, DCS, APC, PM: an answer patty did not ask for, skipped
            var k = i + 2
            while k < n:
                if self.buf[k] == 7:
                    return k + 1 - i
                if self.buf[k] == 0x1B and k + 1 < n and self.buf[k + 1] == 0x5C:
                    return k + 2 - i
                k += 1
            if flush:
                return n - i
            return 0
        if c == 0x1B:
            out.append(key_event("esc"))
            return 1
        var used = self.__plain(i + 1, flush, ALT, out)
        if used == 0:
            return 0
        return used + 1

    def __csi(var self, i: int, flush: bool, out: var list[Event]) -> int:
        """A CSI sequence (`ESC [ params final`).

        i: the ESC's index.
        flush: whether the bytes have stopped.
        out: the events, the sequence's appended.
        returns: the bytes taken, 0 when the sequence is incomplete.
        """
        var n = len(self.buf)
        var k = i + 2
        while k < n and self.buf[k] >= 0x20 and self.buf[k] <= 0x3F:
            k += 1
        if k >= n:
            if k - i > 64:
                return k - i
            if flush:
                out.append(key_event("[", ALT))
                return 2
            return 0
        var fin = char(self.buf[k])
        if self.buf[k] < 0x40 or self.buf[k] > 0x7E:
            # not a CSI sequence after all: ESC [ as alt+[
            out.append(key_event("[", ALT))
            return 2
        var params = decode_utf8(self.buf, i + 2, k)
        if fin == 'M' and params == "":
            # an X10 mouse report: three bytes follow
            if k + 3 >= n:
                if flush:
                    return n - i
                return 0
            var cb = self.buf[k + 1] - 32
            var xm = mouse_event(cb, self.buf[k + 2] - 33, self.buf[k + 3] - 33, (cb & 3) != 3)
            xm.via = "x10"
            out.append(xm)
            return k + 4 - i
        var used = k + 1 - i
        if params.starts_with("<"):
            if fin == 'M' or fin == 'm':
                var f = params.slice(1, len(params)).split(";")
                if len(f) >= 3:
                    var sm = mouse_event(
                        __num(f[0], 0),
                        __num(f[1], 1) - 1,
                        __num(f[2], 1) - 1,
                        fin == 'M',
                    )
                    sm.via = "sgr"
                    out.append(sm)
            return used
        if params.starts_with("?"):
            if fin == 'u':
                out.append(Event("kitty", x = __num(params.slice(1, len(params)), 0)))
            elif fin == 'c':
                out.append(Event("da", text = params))
            return used
        if params.starts_with(">") or params.starts_with("="):
            return used
        var fields = params.split(";")
        if fin == 'u':
            var kev = kitty_key(fields)
            kev.via = "kitty"
            out.append(kev)
            return used
        if fin == '~':
            var code = __num(fields[0].split(":")[0], 0)
            if code == 200:
                self.pasting = true
                return used
            if code == 201:
                return used
            if code == 27 and len(fields) >= 3:
                # xterm's modifyOtherKeys: CSI 27 ; mods ; code ~
                var xev = kitty_key([fields[2], fields[1]])
                xev.via = "xterm"
                out.append(xev)
                return used
            var name = __tilde_name(code)
            if name != "":
                var ma = __mods_action(fields[1] if len(fields) > 1 else "")
                var ev = key_event(name, ma[0])
                ev.action = ma[1]
                if fields[len(fields) - 1].contains(":"):
                    ev.via = "kitty"
                out.append(ev)
            return used
        if fin == 'Z':
            out.append(key_event("tab", SHIFT))
            return used
        if fin == 'I' and params == "":
            out.append(Event("focus"))
            return used
        if fin == 'O' and params == "":
            out.append(Event("blur"))
            return used
        var name = __letter_name(fin)
        if name != "":
            var ma = __mods_action(fields[1] if len(fields) > 1 else "")
            var ev = key_event(name, ma[0])
            ev.action = ma[1]
            if fields[len(fields) - 1].contains(":"):
                ev.via = "kitty"
            out.append(ev)
        return used

def mouse_event(cb: int, x: int, y: int, pressed: bool) -> Event:
    """A mouse event from a report's button byte.

    cb: the button byte (its low bits the button, then shift 4, alt 8,
    ctrl 16, motion 32, wheel 64, extra buttons 128).
    x: the column (0 first).
    y: the row.
    pressed: an SGR report's `M` (else `m`, a release).
    returns: the event.
    """
    var low = cb & 3
    var mods = 0
    if cb & 4 != 0:
        mods = mods | SHIFT
    if cb & 8 != 0:
        mods = mods | ALT
    if cb & 16 != 0:
        mods = mods | CTRL
    var button = ["left", "middle", "right", "none"][low]
    var action = "press" if pressed else "release"
    if cb & 64 != 0:
        button = ["wheel_up", "wheel_down", "wheel_left", "wheel_right"][low]
    elif cb & 128 != 0:
        button = ["back", "forward", "button10", "button11"][low]
    if cb & 32 != 0:
        action = "move" if low == 3 else "drag"
    return Event("mouse", mods = mods, x = x, y = y, button = button, action = action)

def kitty_key(fields: list[str]) -> Event:
    """A key of the kitty keyboard protocol: `CSI code[:shifted[:base]]
    ; mods[:event] ; text u`.

    fields: the sequence's fields (split at `;`).
    returns: the key event.
    """
    var codes = fields[0].split(":")
    var code = __num(codes[0], 0)
    var shifted = __num(codes[1], 0) if len(codes) > 1 else 0
    var ma = __mods_action(fields[1] if len(fields) > 1 else "")
    var mods = ma[0]
    var name = __kitty_name(code)
    var text = ""
    if len(fields) > 2 and fields[2] != "":
        var parts: list[str] = []
        for t in fields[2].split(":"):
            parts.append(str(char(__num(t, 63))))
        text = "".join(parts)
    if name == "":
        name = str(char(code))
        if text == "" and mods & (CTRL | ALT | SUPER) == 0:
            if mods & SHIFT != 0 and shifted > 0:
                text = str(char(shifted))
            elif mods & SHIFT != 0:
                text = name.upper()
            else:
                text = name
    elif code >= 57399 and code <= 57416 and text == "" and mods & (CTRL | ALT | SUPER) == 0:
        text = name
    elif name == "space" and mods & (CTRL | ALT | SUPER) == 0:
        text = " "
    var ev = key_event(name, mods, text)
    ev.action = ma[1]
    return ev
