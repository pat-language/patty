"""patty.term: a terminal user interface for a pat program, drawn by diff.

The program owns its loop: `frame()` writes the frame drawn so far (only
the cells that changed), reads the terminal's events (waiting a little
when nothing happens) and begins the next frame; it returns `false` once
the program asks to quit (`quit()`, Ctrl-C by default) or the input ends.
Widgets are calls that draw and answer at once (an immediate-mode
interface): `list` returns the selected index after this frame's keys
and clicks, `input` the text after this frame's typing. The program
keeps its state in ordinary variables.

    var t = open_terminal()
    var sel = 0
    while t.frame():
        with b = t.block("Files"):
            sel = t.list("files", names, sel)
        if t.key("q"):
            break

A container (`block`, `row`, `column`, `at`, `split_rows`, `split_cols`,
`drag_split`) returns a guard: bound by `with`, the widgets of its block
go inside it, and the guard's drop at the block's end closes it. Inside
a column (a block's inside, the screen) each widget takes the rows it
needs from the top down; inside a row, the columns it needs from the
left; inside a split, the next part.

The terminal is restored when the `Terminal` drops (the end of `main`,
an error or a panic unwinding through it): raw mode off, the alternate
screen left, the mouse, paste, focus and kitty keyboard modes turned
off, the cursor shown. The native library also restores it on SIGTERM,
SIGHUP, SIGINT and SIGQUIT and at exit.

`headless(w, h)` makes a terminal without a tty: its input is what the
program queues (`send`, `send_mouse`, `send_paste`, `send_bytes`,
`resize`), its output is kept (`take_output`), and its screen reads back
as text (`screen`) and styles (`style_at`): the package's tests drive it.
"""

from std.sync import Arc, Mutex, Atomic
from std.time import perf_counter
from style import Style, DEFAULT, BLACK, RED, GREEN, YELLOW, BLUE, MAGENTA, CYAN, WHITE, GRAY, BOLD, DIM, ITALIC, UNDERLINE, REVERSE, STRIKE, rgb
from layout import Rect, Size, fixed, fraction, percent, split_lengths
from width import graphemes, grapheme_width, text_width, truncate
from buffer import Buffer, new_buffer, render
from input import Event, Parser, SHIFT, ALT, CTRL, SUPER, key_event, mouse_event, str_bytes

extern "C":
    fn patty_open() -> int
    fn patty_close()
    fn patty_set_sequences(enter: str, restore: str)
    fn patty_size() -> int
    fn patty_read(buf: ptr[uint8], cap: int, timeout_ms: int) -> int
    fn patty_write(s: str) -> int
    fn patty_flags() -> int
    fn patty_suspend()
    fn patty_env(name: str) -> str
    fn patty_last_error() -> str
    fn patty_wake_fd() -> int

# the cursor, the screen, the modes patty turns on
private ENTER = "\x1b[?1049h\x1b[?25l\x1b[?2004h\x1b[?1004h"
private MOUSE_ON = "\x1b[?1000h\x1b[?1002h\x1b[?1006h"
private MOUSE_OFF = "\x1b[?1006l\x1b[?1002l\x1b[?1000l"
private MOTION_ON = "\x1b[?1003h"
private MOTION_OFF = "\x1b[?1003l"
private LEAVE = "\x1b[?1004l\x1b[?2004l\x1b[0m\x1b[?25h\x1b[?1049l"
# the kitty keyboard protocol's flags query, then the device attributes:
# a terminal that answers the second and not the first lacks the protocol
private QUERY = "\x1b[?u\x1b[c"
# xterm's modifyOtherKeys, level 1, asked for when the kitty protocol is
# missing: tmux then reports Shift+Enter and the like as CSI u
private MODKEYS_ON = "\x1b[>4;1m"
private MODKEYS_OFF = "\x1b[>4m"
private SYNC_BEGIN = "\x1b[?2026h"
private SYNC_END = "\x1b[?2026l"
private BIG = 1000000000
private B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

class TermError:
    """A terminal that cannot open (stdin or stdout is not a tty).

    detail: what failed.
    """
    detail: str

    @trait(Error)
    def message(self) -> str:
        """The error message.

        returns: what failed.
        """
        return self.detail

class Scope:
    """A container's guard: its drop closes the container (bind it with
    `with`).

    rect: the container's inside, in screen cells.
    depth: its place on the terminal's stack of containers.
    closed: the terminal's mark of the containers closed (shared).
    size: a `drag_split`'s first part's size after this frame's drags.
    ratio: a `drag_split_ratio`'s ratio after this frame's drags.
    """
    rect: Rect
    depth: int
    closed: Atomic
    size: int = 0
    ratio: float = 0.0

    def drop(own self):
        """Close the container (and any left open inside it)."""
        if self.closed.load() > self.depth:
            self.closed.store(self.depth)

@clone
class Region:
    """A container on the stack: where its next widget goes.

    rect: its inside.
    kind: 0 a column (widgets top down), 1 a row (left to right), 2 a
    split (each widget, or container, takes the next part).
    cursor: the rows (column), columns (row) or parts (split) taken.
    parts: a split's parts.
    """
    rect: Rect
    kind: int
    cursor: int = 0
    parts: list[Rect] = []

class Tabs:
    """What a tab bar answers.

    selected: the selected tab after this frame's clicks and keys.
    closed: the tab whose close button was clicked this frame, -1 for
    none.
    double: the tab double-clicked this frame (a second click on its
    title within 0.4 s), -1 for none.
    moved: the tab dragged by its title and dropped this frame, at its
    index before the move, -1 for none.
    to: the index the moved tab takes (the tabs between shift by one
    toward its old place); `selected` is `to`.
    """
    selected: int
    closed: int = -1
    double: int = -1
    moved: int = -1
    to: int = -1

def __auto() -> Rect:
    """The rectangle that means "take it from the container".

    returns: a rectangle of width -1.
    """
    return Rect(0, 0, -1, -1)

def __clamp(v: int, lo: int, hi: int) -> int:
    """A value held between two bounds.

    v: the value.
    lo: the lowest.
    hi: the highest (lo wins when hi < lo).
    returns: the value held.
    """
    return max(lo, min(v, hi))

def __tab_hit(xs: list[int], first: int, widths: list[int], x: int) -> int:
    """The tab drawn under a column.

    xs: each shown tab's first column, from the first shown.
    first: the first tab shown.
    widths: every tab's width.
    x: the column.
    returns: the tab's index, -1 on a separator or past the last tab.
    """
    for j in range(len(xs)):
        if x >= xs[j] and x < xs[j] + widths[first + j]:
            return first + j
    return -1

def __tab_drop(xs: list[int], first: int, widths: list[int], x: int) -> int:
    """The place a dragged tab takes when dropped on a column: the tab
    under it (with the separator after it), the first shown before them,
    the last after them.

    xs: each shown tab's first column, from the first shown.
    first: the first tab shown.
    widths: every tab's width.
    x: the column.
    returns: the index the dragged tab takes.
    """
    for j in range(len(xs)):
        if x < xs[j] + widths[first + j] + 1:
            return first + j
    return first + len(xs) - 1

def base64(s: str) -> str:
    """A text's UTF-8 bytes in base64 (OSC 52's encoding).

    s: the text.
    returns: the encoding, padded with `=`.
    """
    var bs = str_bytes(s)
    var out: list[str] = []
    var i = 0
    var n = len(bs)
    while i < n:
        var b0 = bs[i]
        var b1 = bs[i + 1] if i + 1 < n else 0
        var b2 = bs[i + 2] if i + 2 < n else 0
        out.append(str(B64[b0 >> 2]))
        out.append(str(B64[((b0 & 3) << 4) | (b1 >> 4)]))
        out.append(str(B64[((b1 & 15) << 2) | (b2 >> 6)]) if i + 1 < n else "=")
        out.append(str(B64[b2 & 63]) if i + 2 < n else "=")
        i += 3
    return "".join(out)

def wrap(text: str, width: int) -> list[str]:
    """A text cut into lines of at most `width` cells: at its newlines,
    then between words (a word longer than a line is cut where it
    reaches the edge).

    text: the text.
    width: the cells of a line (at least 1).
    returns: the lines, without their newlines.
    """
    var out: list[str] = []
    var w = max(1, width)
    for para in text.split("\n"):
        var line: list[str] = []
        var lw = 0
        var word: list[str] = []
        var ww = 0
        var gs = graphemes(para + " ")
        for gi in range(len(gs)):
            var g = gs[gi]
            var last = gi == len(gs) - 1
            if g == " " or g == "\t":
                # a word ends: on this line, or on the next
                if ww > 0:
                    if lw > 0 and lw + 1 + ww > w:
                        out.append("".join(line))
                        line = []
                        lw = 0
                    if lw > 0:
                        line.append(" ")
                        lw += 1
                    for x in word:
                        line.append(x)
                    lw += ww
                    word = []
                    ww = 0
                elif not last and lw > 0 and lw < w:
                    line.append(" ")
                    lw += 1
                continue
            var gw = grapheme_width(g)
            if ww + gw > w:
                # a word longer than a line: cut it
                if lw > 0:
                    out.append("".join(line))
                    line = []
                    lw = 0
                out.append("".join(word))
                word = []
                ww = 0
            word.append(g)
            ww += gw
        out.append("".join(line))
    return out

class Terminal:
    """A terminal (or a headless one) and the frame being drawn.

    headless: whether it has no tty.
    w: its width in cells.
    h: its height in rows.
    front: what the terminal shows.
    back: the frame being drawn.
    sink: a headless terminal's output (shared with `sink()`).
    closed: the mark the containers' guards leave when they close.
    truecolor: whether true colors are written as such (else as their
    nearest palette entries).
    mouse: whether the mouse is reported.
    motion: whether the moves without a button held are reported too
    (`mouse_motion`).
    kitty_wanted: the kitty keyboard protocol's flags to ask for (0: do
    not use it).
    kitty: 0 while the terminal's answer is awaited, 1 the protocol on,
    -1 the terminal lacks it (xterm's modifyOtherKeys is asked for
    instead).
    parser: the input's parser.
    evs: this frame's events.
    used: which of them a widget took.
    injected: a headless terminal's queued events.
    stack: the open containers, the screen first.
    frames: the frames begun.
    flushed: whether the frame drawn has been written.
    alive: whether the terminal still runs (false once restored or once
    the input has ended).
    quitting: whether `quit()` was called.
    redraw_all: whether the next write redraws every cell.
    redraw_soon: whether the next frame begins without waiting.
    had_events: whether the last frame had events (the next one then
    begins at once, to show their effect).
    focus: the focused widget's id.
    order: the focusable widgets drawn this frame, in order.
    last_order: those of the frame before.
    state: the widgets' remembered numbers (a list's scroll offset, an
    input's cursor), by id.
    dragging: the id of the split whose border is being dragged.
    cursor_x: where the cursor shows after this frame (-1: hidden).
    cursor_y: its row.
    shown_x: where the terminal's cursor is shown (-1: hidden).
    shown_y: its row.
    pending: sequences to write with the next frame (clipboard, title).
    wait_ms: how long a frame waits for input when nothing happens.
    ctrl_c_quits: whether Ctrl-C ends the loop (`frame()` false).
    tab_focus: whether Tab and Shift-Tab move the focus.
    sel_style: a selected item's style in the focused widget.
    border_style: the borders' style.
    accent: the color of the focused widget's border and of a split
    being dragged.
    colors: a color scheme of 18 colors, applied to every cell when the
    frame is written (the default text color, the default background,
    then the 16 basic palette entries: 0-7 and their bright forms 8-15).
    field_bg: a text field's background.
    field_bg_focused: a focused text field's background.
    A cell's `DEFAULT` color becomes the scheme's default, a palette
    entry below 16 the scheme's entry; other colors stay. Empty: no
    scheme (the terminal's own colors).
    """
    headless: bool
    w: int
    h: int
    front: Buffer
    back: Buffer
    sink: Arc[Mutex[str]]
    closed: Atomic
    truecolor: bool = true
    mouse: bool = true
    motion: bool = false
    kitty_wanted: int = 1
    kitty: int = 0
    parser: Parser = Parser()
    evs: list[Event] = []
    used: list[bool] = []
    injected: list[Event] = []
    stack: list[Region] = []
    frames: int = 0
    flushed: bool = true
    alive: bool = true
    quitting: bool = false
    redraw_all: bool = true
    redraw_soon: bool = false
    had_events: bool = false
    focus: str = ""
    order: list[str] = []
    last_order: list[str] = []
    state: dict[str, int] = {}
    dragging: str = ""
    cursor_x: int = -1
    cursor_y: int = -1
    shown_x: int = -1
    shown_y: int = -1
    pending: list[str] = []
    wait_ms: int = 250
    ctrl_c_quits: bool = true
    tab_focus: bool = true
    sel_style: Style = Style(attrs = 32)
    border_style: Style = Style()
    accent: int = 6
    colors: list[int] = []
    field_bg: int = rgb(32, 32, 32)
    field_bg_focused: int = rgb(48, 48, 48)
    # ---- output -------------------------------------------------------

    def __write(var self, s: str):
        """Write bytes to the terminal (a headless one keeps them).

        s: the bytes.
        """
        if s == "":
            return
        if self.headless:
            var g = self.sink.lock()
            g.set(g.get() + s)
        else:
            unsafe:
                patty_write(s)

    def enter_sequence(self) -> str:
        """The sequence that turns the program's modes on: the alternate
        screen, the cursor hidden, bracketed paste, focus reports, the
        mouse (SGR reports of presses, releases and drags), the screen
        cleared.

        returns: the sequence.
        """
        var m = (MOUSE_ON + (MOTION_ON if self.motion else "")) if self.mouse else ""
        return ENTER + m + "\x1b[H\x1b[2J"

    def restore_sequence(self) -> str:
        """The sequence that turns them off, the kitty keyboard
        protocol's flags popped when they were pushed.

        returns: the sequence.
        """
        var kitty = "\x1b[<u" if self.kitty == 1 else ""
        if self.kitty == -1 and self.kitty_wanted > 0:
            kitty = MODKEYS_OFF
        var m = ((MOTION_OFF if self.motion else "") + MOUSE_OFF) if self.mouse else ""
        return kitty + m + LEAVE

    def __register(var self):
        """Hand the enter and restore sequences to the native library
        (its signal and exit handlers write them)."""
        if not self.headless:
            var e = self.enter_sequence()
            if self.kitty == 1:
                e = e + f"\x1b[>{self.kitty_wanted}u"
            elif self.kitty == -1 and self.kitty_wanted > 0:
                e = e + MODKEYS_ON
            unsafe:
                patty_set_sequences(e, self.restore_sequence())

    def restore(var self):
        """Restore the terminal now (the drop does it): the restore
        sequence, then raw mode off. Later frames return false."""
        if not self.alive and self.frames < 0:
            return
        self.__write(self.restore_sequence())
        if not self.headless:
            unsafe:
                patty_close()
        self.alive = false
        self.frames = -1

    def drop(own self):
        """Restore the terminal."""
        self.restore()

    def flush(var self):
        """Write the frame drawn so far: the cells that changed since the
        last write (every cell after a resize), the cursor, the queued
        sequences, inside one synchronized update. `frame()` calls it."""
        self.__sync()
        var parts: list[str] = []
        if self.redraw_all:
            parts.append("\x1b[0m\x1b[H\x1b[2J")
            self.front.clear()
            self.shown_x = -2
            self.redraw_all = false
        if len(self.colors) == 18:
            self.__scheme()
        var cells = render(self.front, self.back, self.truecolor)
        parts.append(cells)
        if self.cursor_x >= 0:
            if cells != "" or self.shown_x != self.cursor_x or self.shown_y != self.cursor_y:
                parts.append(f"\x1b[{self.cursor_y + 1};{self.cursor_x + 1}H")
            if self.shown_x < 0:
                parts.append("\x1b[?25h")
        elif self.shown_x != -1:
            parts.append("\x1b[?25l")
        self.shown_x = self.cursor_x
        self.shown_y = self.cursor_y
        for p in self.pending:
            parts.append(p)
        self.pending = []
        var body = "".join(parts)
        if body != "":
            self.__write(SYNC_BEGIN + body + SYNC_END)
        self.flushed = true

    def __scheme(var self):
        """Map the frame's default and basic palette colors through the
        color scheme (`colors`)."""
        var n = self.back.w * self.back.h
        var dfg = self.colors[0]
        var dbg = self.colors[1]
        for i in range(n):
            var f = self.back.fg[i]
            if f < 0:
                self.back.fg[i] = dfg
            elif f < 16:
                self.back.fg[i] = self.colors[2 + f]
            var b = self.back.bg[i]
            if b < 0:
                self.back.bg[i] = dbg
            elif b < 16:
                self.back.bg[i] = self.colors[2 + b]

    # ---- the loop -----------------------------------------------------

    def frame(var self) -> bool:
        """Write the frame drawn so far, read the terminal's events
        (waiting up to `wait_ms` when nothing happens; not at all after a
        frame with events, or after `request_redraw`), and begin the next
        frame.

        returns: false once `quit()` was called, Ctrl-C pressed (with
        `ctrl_c_quits`), or the input ended.
        """
        if self.frames < 0:
            return false
        if self.frames > 0 and not self.flushed:
            self.flush()
        if self.quitting or not self.alive:
            return false
        self.__gather()
        self.used = []
        for e in self.evs:
            self.used.append(false)
        self.had_events = len(self.evs) > 0
        if self.frames > 0:
            self.last_order = self.order.clone()
        var quit = false
        for k in range(len(self.evs)):
            var e = self.evs[k].clone()
            match e.kind:
                case "resize":
                    self.__resize(e.x, e.y)
                case "kitty":
                    self.used[k] = true
                    if self.kitty == 0 and self.kitty_wanted > 0:
                        self.kitty = 1
                        self.pending.append(f"\x1b[>{self.kitty_wanted}u")
                        self.__register()
                case "da":
                    self.used[k] = true
                    if self.kitty == 0:
                        self.kitty = -1
                        if self.kitty_wanted > 0:
                            # no kitty protocol (tmux, mosh): xterm's
                            # modifyOtherKeys, which tmux passes on as CSI u
                            # (Shift+Enter, Ctrl+Enter told apart)
                            self.pending.append(MODKEYS_ON)
                            self.__register()
                case "key":
                    if self.ctrl_c_quits and e.spec() == "ctrl+c" and e.action == "press":
                        quit = true
                    if self.tab_focus and e.key == "tab" and e.action != "release" and len(self.last_order) > 0 and (e.mods == 0 or e.mods == SHIFT):
                        self.used[k] = true
                        self.__cycle_focus(e.mods == SHIFT)
                case _:
                    pass
        if quit:
            self.quitting = true
            return false
        if not self.alive:
            return false
        # begin the frame
        self.back.clear()
        self.stack = [Region(Rect(0, 0, self.w, self.h), 0)]
        self.closed.store(BIG)
        self.order = []
        if len(self.last_order) > 0 and self.focus != "" and not self.last_order.contains(self.focus):
            self.focus = ""
        self.cursor_x = -1
        self.cursor_y = -1
        self.redraw_soon = false
        self.flushed = false
        self.frames += 1
        return true

    def __read(var self, timeout_ms: int) -> int:
        """Read what the terminal sent, waiting up to a timeout, into the
        parser.

        timeout_ms: the wait (0: none).
        returns: the bytes read, 0 for none, -1 at the end of input.
        """
        var got = 0
        unsafe:
            var buf: ptr[uint8] = alloc(4096)
            var n = patty_read(buf, 4096, timeout_ms)
            if n > 0:
                var bs: list[int] = []
                for i in range(n):
                    bs.append(int(buf[i]))
                self.parser.feed(bs)
            buf.free()
            got = n
        return got

    def __gather(var self):
        """This frame's events: a headless terminal's queue, or what the
        terminal sends (a sequence cut short waits 30 ms for its rest),
        and a resize the native library saw."""
        if self.headless:
            self.evs = self.injected.clone()
            self.injected = []
            return
        var timeout = 0 if self.had_events or self.redraw_soon else self.wait_ms
        var n = self.__read(timeout)
        if n < 0:
            self.alive = false
        self.evs = self.parser.parse(false)
        if self.parser.pending():
            self.__read(30)
            var more = self.parser.parse(true)
            for e in move more:
                self.evs.append(e)
        var flags = 0
        unsafe:
            flags = patty_flags()
        if flags & 1 != 0:
            var sz = 0
            unsafe:
                sz = patty_size()
            if sz > 0 and (sz / 65536 != self.w or sz % 65536 != self.h):
                self.evs.append(Event("resize", x = sz / 65536, y = sz % 65536))
        if flags & 2 != 0:
            self.redraw_all = true

    def __resize(var self, w: int, h: int):
        """Take a new size: both grids made anew, every cell redrawn.

        w: the width.
        h: the height.
        """
        self.w = max(1, w)
        self.h = max(1, h)
        self.front = new_buffer(self.w, self.h)
        self.back = new_buffer(self.w, self.h)
        self.redraw_all = true

    def __cycle_focus(var self, back: bool):
        """Move the focus to the next (or previous) focusable widget of the
        last frame.

        back: toward the previous.
        """
        var n = len(self.last_order)
        var i = -1
        for k in range(n):
            if self.last_order[k] == self.focus:
                i = k
        if i < 0:
            self.focus = self.last_order[n - 1 if back else 0]
        else:
            self.focus = self.last_order[(i + (n - 1 if back else 1)) % n]

    def quit(var self):
        """End the loop: the next `frame()` returns false."""
        self.quitting = true

    def request_redraw(var self):
        """Begin the next frame without waiting for input (an animation, a
        job's progress)."""
        self.redraw_soon = true

    def suspend(var self):
        """Stop the program as Ctrl-Z does in a shell (the terminal
        restored meanwhile); every cell is redrawn when it continues."""
        if not self.headless:
            self.flush()
            unsafe:
                patty_suspend()
            self.redraw_all = true

    def wake_fd(var self) -> int:
        """A descriptor whose write wakes the loop: a byte written to it
        (by a thread, or a native library's thread: a terminal emulator's
        reader, a file watcher) ends the wait of `frame()` at once, and
        the frame begins without input events. Made on the first call.

        returns: the write end of patty's wake pipe (non-blocking, closed
        on exec), -1 for a headless terminal or when the pipe cannot be
        made.
        """
        if self.headless:
            return -1
        var fd = -1
        unsafe:
            fd = patty_wake_fd()
        return fd

    def copy(var self, text: str):
        """Put a text on the system clipboard (OSC 52, written with the next
        frame). Inside tmux, `set -g set-clipboard on` lets it through.

        text: the text.
        """
        self.pending.append("\x1b]52;c;" + base64(text) + "\x07")

    def mouse_motion(var self, on: bool):
        """Turn the reports of the mouse's moves without a button held on
        or off (any-motion, mode 1003, written with the next frame): a
        program that follows the pointer turns them on for as long as it
        needs them, since every move is then an event. The restore
        sequence turns them off. Nothing changes without the mouse.

        on: whether moves are reported.
        """
        if not self.mouse or on == self.motion:
            return
        self.motion = on
        self.pending.append(MOTION_ON if on else MOTION_OFF)
        self.__register()

    def set_title(var self, title: str):
        """Set the terminal window's title (OSC 2, with the next frame).

        title: the title.
        """
        self.pending.append("\x1b]2;" + title.replace("\x07", "") + "\x07")

    # ---- events -------------------------------------------------------

    def events(self) -> list[Event]:
        """This frame's events, in order (those widgets took included).

        returns: copies of them.
        """
        return self.evs.clone()

    def key(var self, spec: str) -> bool:
        """Whether a key was pressed this frame (or repeated) that no widget
        took; it is taken.

        spec: the key with its modifiers, as `Event.spec` writes it
        ("q", "ctrl+s", "alt+shift+left", "enter", "f5").
        returns: true when pressed.
        """
        self.__sync()
        for k in range(len(self.evs)):
            if not self.used[k] and self.evs[k].kind == "key" and self.evs[k].action != "release" and self.evs[k].spec() == spec:
                self.used[k] = true
                return true
        return false

    def take_events(var self, kind: str, rect: Rect = __auto()) -> list[Event]:
        """The events of a kind that no widget took this frame, taken now:
        a program that routes input itself (an editor's keys, a terminal
        emulator forwarding everything) takes what the widgets left.

        kind: "key", "mouse", "paste", "focus", "blur" ("" for every
        kind).
        rect: for the mouse, only the events inside this rectangle, in
        screen cells (default: anywhere).
        returns: the events, in order.
        """
        self.__sync()
        var out: list[Event] = []
        for k in range(len(self.evs)):
            if self.used[k] or (kind != "" and self.evs[k].kind != kind):
                continue
            if rect.w >= 0 and self.evs[k].kind == "mouse" and not rect.contains(self.evs[k].x, self.evs[k].y):
                continue
            if self.evs[k].kind == "resize" or self.evs[k].kind == "kitty" or self.evs[k].kind == "da":
                continue
            self.used[k] = true
            out.append(self.evs[k].clone())
        return out

    def clicked(var self, r: Rect) -> bool:
        """Whether the left button was pressed inside a rectangle this
        frame (a press no widget took).

        r: the rectangle, in screen cells.
        returns: true when clicked.
        """
        for k in range(len(self.evs)):
            var e = self.evs[k].clone()
            if not self.used[k] and e.kind == "mouse" and e.action == "press" and e.button == "left" and r.contains(e.x, e.y):
                self.used[k] = true
                return true
        return false

    def focused(self, id: str) -> bool:
        """Whether a widget has the focus.

        id: the widget's id.
        returns: true when it has.
        """
        return self.focus == id

    def set_focus(var self, id: str):
        """Give a widget the focus.

        id: the widget's id.
        """
        self.focus = id

    def __focusable(var self, id: str, r: Rect) -> bool:
        """Register a focusable widget: a left press inside it focuses it;
        the first one drawn has the focus when no widget has.

        id: the widget's id.
        r: its rectangle.
        returns: whether it has the focus.
        """
        self.order.append(id)
        for k in range(len(self.evs)):
            var e = self.evs[k].clone()
            if not self.used[k] and e.kind == "mouse" and e.action == "press" and e.button == "left" and r.contains(e.x, e.y):
                self.focus = id
        if self.focus == "":
            self.focus = id
        return self.focus == id

    # ---- layout -------------------------------------------------------

    def __sync(var self):
        """Close the containers whose guards have dropped."""
        var c = self.closed.load()
        if c < len(self.stack):
            var keep = max(1, c)
            var st: list[Region] = []
            for i in range(keep):
                st.append(self.stack[i].clone())
            self.stack = st
        self.closed.store(BIG)

    def region(var self) -> Rect:
        """The inside of the innermost open container (the screen at the
        top level).

        returns: its rectangle, in screen cells.
        """
        self.__sync()
        return self.stack[len(self.stack) - 1].rect

    def area(self) -> Rect:
        """The whole screen.

        returns: its rectangle.
        """
        return Rect(0, 0, self.w, self.h)

    def size(self) -> (int, int):
        """The screen's size.

        returns: its width and height.
        """
        return (self.w, self.h)

    def __alloc(var self, want_w: int, want_h: int) -> Rect:
        """The rectangle for the next widget or container inside the
        innermost one: in a column, `want_h` rows (0: those left) across its
        width; in a row, `want_w` columns (0: those left) and a column
        between two widgets; in a split, its next part.

        want_w: the columns wanted (in a row).
        want_h: the rows wanted (in a column).
        returns: the rectangle (empty when the container is full).
        """
        self.__sync()
        var top = len(self.stack) - 1
        var r = self.stack[top].rect
        var cur = self.stack[top].cursor
        match self.stack[top].kind:
            case 0:
                var left = max(0, r.h - cur)
                var h = left if want_h <= 0 else min(want_h, left)
                self.stack[top].cursor = cur + h
                return Rect(r.x, r.y + cur, r.w, h)
            case 1:
                var left = max(0, r.w - cur)
                var w = left if want_w <= 0 else min(want_w, left)
                self.stack[top].cursor = cur + w + 1
                return Rect(r.x + cur, r.y, w, r.h)
            case _:
                self.stack[top].cursor = cur + 1
                if cur < len(self.stack[top].parts):
                    return self.stack[top].parts[cur]
                return Rect(r.x, r.y, 0, 0)

    def __take(var self, rect: Rect, want_w: int, want_h: int) -> Rect:
        """A widget's rectangle: the one given, else `__alloc`'s.

        rect: the rectangle given (width -1: none).
        want_w: the columns wanted in a row.
        want_h: the rows wanted in a column.
        returns: the rectangle, cut to the screen.
        """
        var r = rect if rect.w >= 0 else self.__alloc(want_w, want_h)
        return r.intersect(Rect(0, 0, self.w, self.h))

    def __push(var self, r: Rect, kind: int, parts: own list[Rect]) -> Scope:
        """Open a container.

        r: its inside.
        kind: 0 a column, 1 a row, 2 a split.
        parts: a split's parts.
        returns: its guard.
        """
        self.__sync()
        self.stack.append(Region(r, kind, 0, move parts))
        return Scope(r, len(self.stack) - 1, self.closed.clone())

    def at(var self, rect: Rect) -> Scope:
        """A column over a given rectangle: its widgets take its rows top
        down.

        rect: the rectangle, in screen cells.
        returns: its guard.
        """
        return self.__push(rect.intersect(Rect(0, 0, self.w, self.h)), 0, [])

    def column(var self, width: int = 0, rect: Rect = __auto()) -> Scope:
        """A column: its widgets one under the other.

        width: its width inside a row (0: the columns left).
        rect: its rectangle (default: from the container).
        returns: its guard.
        """
        return self.__push(self.__take(rect, width, 0), 0, [])

    def row(var self, height: int = 1, rect: Rect = __auto()) -> Scope:
        """A row: its widgets side by side, a column apart.

        height: its height inside a column (0: the rows left).
        rect: its rectangle (default: from the container).
        returns: its guard.
        """
        return self.__push(self.__take(rect, 0, height), 1, [])

    def split_rows(var self, sizes: list[Size], gap: int = 0, rect: Rect = __auto()) -> Scope:
        """A split into parts stacked top to bottom: each widget or
        container inside takes the next part.

        sizes: the parts' heights (`fixed`, `percent`, `fraction`).
        gap: the rows between two parts.
        rect: its rectangle (default: from the container).
        returns: its guard.
        """
        var r = self.__take(rect, 0, 0)
        var parts: list[Rect] = []
        var y = r.y
        for l in split_lengths(r.h, sizes, gap):
            parts.append(Rect(r.x, y, r.w, l))
            y += l + gap
        return self.__push(r, 2, move parts)

    def split_cols(var self, sizes: list[Size], gap: int = 0, rect: Rect = __auto()) -> Scope:
        """A split into parts side by side: each widget or container inside
        takes the next part.

        sizes: the parts' widths (`fixed`, `percent`, `fraction`).
        gap: the columns between two parts.
        rect: its rectangle (default: from the container).
        returns: its guard.
        """
        var r = self.__take(rect, 0, 0)
        var parts: list[Rect] = []
        var x = r.x
        for l in split_lengths(r.w, sizes, gap):
            parts.append(Rect(x, r.y, l, r.h))
            x += l + gap
        return self.__push(r, 2, move parts)

    def drag_split(
        var self,
        id: str,
        size: int,
        rows: bool = false,
        rect: Rect = __auto(),
    ) -> Scope:
        """A split into two parts with a border the mouse drags: the first
        part takes `size` cells, the border one, the second the rest. Each
        widget or container inside takes the next part. A size of 0 hides
        the first part (the border stays, to drag it back); the largest,
        the second.

        id: the split's id (its drag is remembered across frames).
        size: the first part's size, in cells.
        rows: the parts stacked top to bottom (else side by side).
        rect: its rectangle (default: from the container).
        returns: its guard; `size` is the first part's size after this
        frame's drags (store it for the next frame).
        """
        var r = self.__take(rect, 0, 0)
        var total = r.h if rows else r.w
        var s = __clamp(size, 0, max(0, total - 1))
        var origin = r.y if rows else r.x
        for k in range(len(self.evs)):
            var e = self.evs[k].clone()
            if self.used[k] or e.kind != "mouse":
                continue
            var pos = e.y if rows else e.x
            var across = r.x <= e.x and e.x < r.right() if rows else r.y <= e.y and e.y < r.bottom()
            if e.action == "press" and e.button == "left" and across and pos == origin + s:
                self.dragging = id
                self.used[k] = true
            elif self.dragging == id and (e.action == "drag" or e.action == "move"):
                s = __clamp(pos - origin, 0, max(0, total - 1))
                self.used[k] = true
            elif self.dragging == id and e.action == "release":
                s = __clamp(pos - origin, 0, max(0, total - 1))
                self.dragging = ""
                self.used[k] = true
        var bst = Style(self.accent, -1, BOLD) if self.dragging == id else self.border_style
        var parts: list[Rect] = []
        if total > 0:
            if rows:
                self.back.fill(r.x, r.y + s, r.w, 1, "─", bst)
                parts = [Rect(r.x, r.y, r.w, s), Rect(r.x, r.y + s + 1, r.w, max(0, r.h - s - 1))]
            else:
                self.back.fill(r.x + s, r.y, 1, r.h, "│", bst)
                parts = [Rect(r.x, r.y, s, r.h), Rect(r.x + s + 1, r.y, max(0, r.w - s - 1), r.h)]
        var g = self.__push(r, 2, move parts)
        g.size = s
        return g

    def drag_split_ratio(
        var self,
        id: str,
        ratio: float,
        rows: bool = false,
        rect: Rect = __auto(),
    ) -> Scope:
        """`drag_split` with the first part's size as a ratio of the room
        the two parts share (0.0 hides the first part, 1.0 the second).

        id: the split's id.
        ratio: the ratio, 0.0 to 1.0.
        rows: the parts stacked top to bottom (else side by side).
        rect: its rectangle (default: from the container).
        returns: its guard; `ratio` is the ratio after this frame's drags
        (unchanged when nothing was dragged).
        """
        var r = self.__take(rect, 0, 0)
        var room = max(0, (r.h if rows else r.w) - 1)
        var size = int(ratio * float(room) + 0.5)
        var g = self.drag_split(id, size, rows, r)
        g.ratio = ratio if g.size == size or room == 0 else float(g.size) / float(room)
        return g

    def block(
        var self,
        title: str = "",
        rect: Rect = __auto(),
        height: int = 0,
        focused: bool = false,
    ) -> Scope:
        """A box with a border and a title: its widgets go inside, top down.

        title: the title, on the top border ("" for none).
        rect: its rectangle (default: from the container).
        height: its height in a column (0: the rows left).
        focused: draw the border in the accent color.
        returns: its guard; `rect` is the inside.
        """
        var r = self.__take(rect, 0, height)
        var st = Style(self.accent, -1, 0) if focused else self.border_style
        if r.w >= 2 and r.h >= 2:
            var x1 = r.x + r.w - 1
            var y1 = r.y + r.h - 1
            self.back.fill(r.x + 1, r.y, r.w - 2, 1, "─", st)
            self.back.fill(r.x + 1, y1, r.w - 2, 1, "─", st)
            self.back.fill(r.x, r.y + 1, 1, r.h - 2, "│", st)
            self.back.fill(x1, r.y + 1, 1, r.h - 2, "│", st)
            self.back.set(r.x, r.y, "┌", 1, st)
            self.back.set(x1, r.y, "┐", 1, st)
            self.back.set(r.x, y1, "└", 1, st)
            self.back.set(x1, y1, "┘", 1, st)
            if title != "" and r.w > 4:
                self.back.put(
                    r.x + 1,
                    r.y,
                    " " + truncate(title, r.w - 4) + " ",
                    st.with_attrs(BOLD),
                    r.x + 1,
                    x1,
                )
        return self.__push(r.inner(1), 0, [])

    def space(var self, n: int = 1):
        """Leave cells empty: n rows in a column, n columns in a row, n parts
        in a split.

        n: how many.
        """
        for i in range(n):
            self.__alloc(1, 1)

    # ---- drawing ------------------------------------------------------

    def put(var self, x: int, y: int, text: str, style: Style = Style()) -> int:
        """Draw a text on one row of the innermost container, at a place
        relative to its inside, clipped to it (custom drawing: an editor's
        lines). Grapheme clusters take their width; a tab is a space.

        x: the column, from the container's left.
        y: the row, from its top.
        text: the text.
        style: its style.
        returns: the cells the text takes.
        """
        var r = self.region()
        if y < 0 or y >= r.h:
            return text_width(text)
        return self.back.put(r.x + x, r.y + y, text, style, r.x, r.right())

    def put_link(var self, x: int, y: int, text: str, url: str, style: Style = Style()) -> int:
        """Draw a text as `put` does, as a hyperlink to a URL (OSC 8: a
        terminal that knows it opens the URL on a click; others show the
        text).

        x: the column, from the container's left.
        y: the row, from its top.
        text: the text.
        url: the URL.
        style: its style.
        returns: the cells the text takes.
        """
        self.back.pen_link = url
        var n = self.put(x, y, text, style)
        self.back.pen_link = ""
        return n

    def fill(var self, style: Style = Style(), g: str = " "):
        """Fill the innermost container's inside.

        style: the style.
        g: the single-width cluster to fill with (" ": blank).
        """
        var r = self.region()
        self.back.fill(r.x, r.y, r.w, r.h, g, style)

    def set_cursor(var self, x: int, y: int):
        """Show the cursor after this frame, at a place relative to the
        innermost container (an editor's caret); hidden by default.

        x: the column, from the container's left.
        y: the row, from its top.
        """
        var r = self.region()
        if x >= 0 and y >= 0 and x < r.w and y < r.h:
            self.cursor_x = r.x + x
            self.cursor_y = r.y + y

    # ---- widgets ------------------------------------------------------

    def label(var self, text: str, style: Style = Style()):
        """A line of text (cut at the container's edge).

        text: the text (a newline ends it).
        style: its style.
        """
        var line = text.split("\n")[0]
        var r = self.__alloc(text_width(line), 1)
        if r.h > 0:
            self.back.put(r.x, r.y, line, style, r.x, r.right())

    def paragraph(
        var self,
        text: str,
        style: Style = Style(),
        wrap_lines: bool = true,
        height: int = 0,
        scroll: int = 0,
    ) -> int:
        """Text over several lines, wrapped between words.

        text: the text.
        style: its style.
        wrap_lines: wrap at the edge (else each line is cut there).
        height: its rows in a column (0: as many as its lines, at most
        those left).
        scroll: the lines skipped at the top.
        returns: its lines after wrapping (to scroll by).
        """
        var probe = self.region()
        var width = probe.w
        var lines = wrap(text, width) if wrap_lines else text.split("\n")
        var want = height if height > 0 else len(lines) - max(0, scroll)
        var r = self.__alloc(width, max(1, want))
        for i in range(r.h):
            var k = i + max(0, scroll)
            if k < len(lines):
                self.back.put(r.x, r.y + i, lines[k], style, r.x, r.right())
        return len(lines)

    def __list_keys(var self, id: str, sel: int, n: int, page: int) -> int:
        """A focused list's keys: up, down, page up, page down, home, end.

        id: the list's id.
        sel: the selection.
        n: the items.
        page: the rows shown.
        returns: the selection after them.
        """
        var s = sel
        for k in range(len(self.evs)):
            var e = self.evs[k].clone()
            if self.used[k] or e.kind != "key" or e.action == "release" or e.mods != 0:
                continue
            var taken = true
            match e.key:
                case "up":
                    s = s - 1
                case "down":
                    s = s + 1
                case "pageup":
                    s = s - max(1, page - 1)
                case "pagedown":
                    s = s + max(1, page - 1)
                case "home":
                    s = 0
                case "end":
                    s = n - 1
                case _:
                    taken = false
            if taken:
                self.used[k] = true
        return __clamp(s, 0, n - 1)

    def __scroll_rows(var self, id: str, r: Rect, sel: int, n: int, top: int) -> (int, int):
        """A list's mouse: a left press selects the row under it, the wheel
        scrolls; then the offset that shows the selection when it moved.

        id: the list's id.
        r: the rows' rectangle.
        sel: the selection.
        n: the items.
        top: the selection before this frame.
        returns: the selection and the scroll offset.
        """
        var off = self.state.get(id + ".off").unwrap_or(0)
        var s = sel
        for k in range(len(self.evs)):
            var e = self.evs[k].clone()
            if self.used[k] or e.kind != "mouse" or not r.contains(e.x, e.y):
                continue
            if e.action == "press" and e.button == "left":
                var row = off + e.y - r.y
                if row < n:
                    s = row
                self.used[k] = true
            elif e.button == "wheel_up":
                off -= 3
                self.used[k] = true
            elif e.button == "wheel_down":
                off += 3
                self.used[k] = true
        if s != top or self.state.get(id + ".sel").unwrap_or(-1) != s:
            if s < off:
                off = s
            if s >= off + r.h:
                off = s - r.h + 1
        off = __clamp(off, 0, max(0, n - r.h))
        self.state[id + ".off"] = off
        self.state[id + ".sel"] = s
        return (s, off)

    def __scrollbar(var self, r: Rect, off: int, n: int):
        """A scroll bar in a rectangle's last column, when the items
        overflow it.

        r: the rectangle.
        off: the first item shown.
        n: the items.
        """
        if n <= r.h or r.h < 2 or r.w < 2:
            return
        var thumb = max(1, r.h * r.h / n)
        var pos = (r.h - thumb) * off / max(1, n - r.h)
        var x = r.x + r.w - 1
        for i in range(r.h):
            var g = "█" if i >= pos and i < pos + thumb else "│"
            self.back.set(x, r.y + i, g, 1, Style(GRAY, -1, 0))

    def list(
        var self,
        id: str,
        items: list[str],
        selected: int,
        height: int = 0,
        style: Style = Style(),
    ) -> int:
        """A list of items, one selected: up, down, page up, page down,
        home and end move the selection when it has the focus; a click
        selects; the wheel scrolls. The selected row starts with `>`.

        id: its id (focus and scrolling are remembered by it).
        items: the items' texts.
        selected: the selected index.
        height: its rows in a column (0: those left).
        style: the items' style.
        returns: the selected index after this frame (-1 for no items).
        """
        var r = self.__take(__auto(), 0, height)
        var n = len(items)
        var focused = self.__focusable(id, r)
        if n == 0:
            return -1
        var sel = __clamp(selected, 0, n - 1)
        if focused:
            sel = self.__list_keys(id, sel, n, r.h)
        var so = self.__scroll_rows(id, r, sel, n, __clamp(selected, 0, n - 1))
        sel = so[0]
        var off = so[1]
        var sst = self.sel_style if focused else Style(attrs = BOLD)
        for i in range(r.h):
            var k = off + i
            if k >= n:
                break
            var st = sst if k == sel else style
            if k == sel:
                self.back.fill(r.x, r.y + i, r.w, 1, " ", st)
            self.back.put(r.x, r.y + i, ("> " if k == sel else "  ") + items[k], st, r.x, r.right())
        self.__scrollbar(r, off, n)
        return sel

    def table(
        var self,
        id: str,
        header: list[str],
        rows: list[list[str]],
        widths: list[Size],
        selected: int,
        height: int = 0,
    ) -> int:
        """A table: a header, then rows, one selected (keys, clicks and the
        wheel as in `list`). The selected row starts with `>`.

        id: its id.
        header: the columns' titles.
        rows: each row's cells.
        widths: the columns' widths (`fixed`, `percent`, `fraction`).
        selected: the selected row.
        height: its rows in a column, the header's included (0: those
        left).
        returns: the selected row after this frame (-1 for no rows).
        """
        var r = self.__take(__auto(), 0, height)
        var focused = self.__focusable(id, r)
        var cols = split_lengths(max(0, r.w - 2), widths, 1)
        if r.h > 0:
            var x = r.x + 2
            for c in range(min(len(cols), len(header))):
                self.back.put(
                    x,
                    r.y,
                    header[c],
                    Style(attrs = BOLD | UNDERLINE),
                    x,
                    min(x + cols[c], r.right()),
                )
                x += cols[c] + 1
        var body = Rect(r.x, r.y + 1, r.w, max(0, r.h - 1))
        var n = len(rows)
        if n == 0:
            return -1
        var sel = __clamp(selected, 0, n - 1)
        if focused:
            sel = self.__list_keys(id, sel, n, body.h)
        var so = self.__scroll_rows(id, body, sel, n, __clamp(selected, 0, n - 1))
        sel = so[0]
        var off = so[1]
        var sst = self.sel_style if focused else Style(attrs = BOLD)
        for i in range(body.h):
            var k = off + i
            if k >= n:
                break
            var st = sst if k == sel else Style()
            var y = body.y + i
            if k == sel:
                self.back.fill(body.x, y, body.w, 1, " ", st)
                self.back.put(body.x, y, ">", st, body.x, body.right())
            var x = body.x + 2
            for c in range(min(len(cols), len(rows[k]))):
                self.back.put(x, y, rows[k][c], st, x, min(x + cols[c], body.right()))
                x += cols[c] + 1
        self.__scrollbar(body, off, n)
        return sel

    def input(var self, id: str, value: str, width: int = 0, placeholder: str = "") -> str:
        """A one-line text field: typing and pasting insert at the cursor;
        left, right, home, end (ctrl+a, ctrl+e), ctrl+left and ctrl+right
        (by word) move it; backspace, delete, ctrl+w (a word back), ctrl+u
        (to the start) and ctrl+k (to the end) delete. A click focuses it
        and places the cursor. Enter is left to the program
        (`t.key("enter")`).

        id: its id.
        value: its text.
        width: its width in a row (0: the columns left).
        placeholder: shown dimmed while the text is empty.
        returns: the text after this frame.
        """
        var r = self.__take(__auto(), width, 1)
        var focused = self.__focusable(id, r)
        var gs = graphemes(value)
        var cur = __clamp(self.state.get(id + ".cur").unwrap_or(len(gs)), 0, len(gs))
        var scroll = __clamp(self.state.get(id + ".scroll").unwrap_or(0), 0, len(gs))
        for k in range(len(self.evs)):
            var e = self.evs[k].clone()
            if self.used[k]:
                continue
            if e.kind == "mouse" and e.action == "press" and e.button == "left" and r.contains(e.x, e.y):
                var col = e.x - r.x
                var c = scroll
                var acc = 0
                while c < len(gs) and acc + grapheme_width(gs[c]) <= col:
                    acc += grapheme_width(gs[c])
                    c += 1
                cur = c
                self.used[k] = true
                continue
            if not focused:
                continue
            if e.kind == "paste":
                var ins = graphemes(e.text.replace("\n", " "))
                var ng: list[str] = []
                for i in range(cur):
                    ng.append(gs[i])
                for g in ins:
                    ng.append(g)
                for i in range(cur, len(gs)):
                    ng.append(gs[i])
                gs = ng
                cur += len(ins)
                self.used[k] = true
                continue
            if e.kind != "key" or e.action == "release":
                continue
            var spec = e.spec()
            var taken = true
            if e.text != "" and e.mods & (CTRL | ALT | SUPER) == 0:
                var ins = graphemes(e.text)
                var ng: list[str] = []
                for i in range(cur):
                    ng.append(gs[i])
                for g in ins:
                    ng.append(g)
                for i in range(cur, len(gs)):
                    ng.append(gs[i])
                gs = ng
                cur += len(ins)
            elif spec == "left":
                cur = max(0, cur - 1)
            elif spec == "right":
                cur = min(len(gs), cur + 1)
            elif spec == "home" or spec == "ctrl+a":
                cur = 0
            elif spec == "end" or spec == "ctrl+e":
                cur = len(gs)
            elif spec == "ctrl+left" or spec == "alt+b":
                cur = __word_back(gs, cur)
            elif spec == "ctrl+right" or spec == "alt+f":
                cur = __word_forward(gs, cur)
            elif spec == "backspace" or spec == "shift+backspace":
                if cur > 0:
                    gs = __cut(gs, cur - 1, cur)
                    cur -= 1
            elif spec == "delete":
                if cur < len(gs):
                    gs = __cut(gs, cur, cur + 1)
            elif spec == "ctrl+w" or spec == "alt+backspace" or spec == "ctrl+backspace":
                var b = __word_back(gs, cur)
                gs = __cut(gs, b, cur)
                cur = b
            elif spec == "ctrl+u":
                gs = __cut(gs, 0, cur)
                cur = 0
            elif spec == "ctrl+k":
                gs = __cut(gs, cur, len(gs))
            else:
                taken = false
            if taken:
                self.used[k] = true
        # the window over the text that shows the cursor
        if cur < scroll:
            scroll = cur
        var room = max(1, r.w - 1)
        var used_w = 0
        for i in range(scroll, cur):
            used_w += grapheme_width(gs[i])
        while used_w > room and scroll < cur:
            used_w -= grapheme_width(gs[scroll])
            scroll += 1
        self.state[id + ".cur"] = cur
        self.state[id + ".scroll"] = scroll
        if r.h > 0 and r.w > 0:
            var bg = Style(-1, self.field_bg_focused, 0) if focused else Style(-1, self.field_bg, 0)
            self.back.fill(r.x, r.y, r.w, 1, " ", bg)
            if len(gs) == 0 and placeholder != "":
                self.back.put(r.x, r.y, placeholder, Style(GRAY, bg.bg, ITALIC), r.x, r.right())
            else:
                var parts: list[str] = []
                for i in range(scroll, len(gs)):
                    parts.append(gs[i])
                self.back.put(r.x, r.y, "".join(parts), bg, r.x, r.right())
            if focused and r.x + used_w < r.right():
                self.cursor_x = r.x + used_w
                self.cursor_y = r.y
        return "".join(gs)

    def gauge(var self, fraction: float, label: str = "", color: int = 2, width: int = 0):
        """A progress bar, a label centered on it.

        fraction: how far, 0.0 to 1.0.
        label: its text ("" for none).
        color: the bar's color.
        width: its width in a row (0: the columns left).
        """
        var r = self.__take(__auto(), width, 1)
        if r.w <= 0 or r.h <= 0:
            return
        var f = max(0.0, min(1.0, fraction))
        var eighths = int(f * float(r.w * 8) + 0.5)
        var full = eighths / 8
        var part = eighths % 8
        var blocks = ["", "▏", "▎", "▍", "▌", "▋", "▊", "▉"]
        for i in range(r.w):
            if i < full:
                self.back.set(r.x + i, r.y, "█", 1, Style(color, -1, 0))
            elif i == full and part > 0:
                self.back.set(r.x + i, r.y, blocks[part], 1, Style(color, -1, 0))
            else:
                self.back.set(r.x + i, r.y, "░", 1, Style(GRAY, -1, 0))
        if label != "":
            var lw = text_width(label)
            var x0 = r.x + max(0, (r.w - lw) / 2)
            var gs = graphemes(truncate(label, r.w))
            var x = x0
            for g in gs:
                var gw = grapheme_width(g)
                var st = Style(BLACK, color, BOLD) if x - r.x < full else Style(-1, -1, BOLD)
                self.back.set(x, r.y, g, gw, st)
                x += gw

    def button(var self, text: str) -> bool:
        """A button, `[ text ]`: a click, or enter or space while it has
        the focus, presses it.

        text: its text (also its id).
        returns: whether it was pressed this frame.
        """
        var label = "[ " + text + " ]"
        var r = self.__take(__auto(), text_width(label), 1)
        var focused = self.__focusable("button:" + text, r)
        var pressed = false
        for k in range(len(self.evs)):
            var e = self.evs[k].clone()
            if self.used[k]:
                continue
            if e.kind == "mouse" and e.action == "press" and e.button == "left" and r.contains(e.x, e.y):
                pressed = true
                self.used[k] = true
            elif focused and e.kind == "key" and e.action == "press" and (e.spec() == "enter" or e.spec() == "space"):
                pressed = true
                self.used[k] = true
        if r.h > 0:
            self.back.put(
                r.x,
                r.y,
                label,
                self.sel_style if focused else Style(attrs = BOLD),
                r.x,
                r.right(),
            )
        return pressed

    def tabs(var self, id: str, titles: list[str], selected: int, closable: bool = false) -> Tabs:
        """A tab bar on one row: a click on a title selects it, left and
        right move the selection while it has the focus; with `closable`,
        each tab has a `×` whose click closes it. A title pressed and
        dragged moves its tab: while the button is held the tab shows in
        the accent color and a `┃` marks where it lands; released over
        another tab, it takes that tab's place (the caller reorders its
        tabs from `moved` and `to`); a release taken by another widget
        ends the drag with no move at the next press or buttonless move.
        The tabs scroll to show the selected one, and back as far as the
        bar's width allows.

        id: its id (a drag is remembered across frames).
        titles: the tabs' titles.
        selected: the selected tab.
        closable: give each tab a close button.
        returns: the selected tab after this frame, the tab closed, the
        tab double-clicked and the tab moved with its new index (-1 for
        none).
        """
        var r = self.__take(__auto(), 0, 1)
        var focused = self.__focusable(id, r)
        var n = len(titles)
        var res = Tabs(__clamp(selected, 0, n - 1) if n > 0 else -1)
        if n == 0 or r.w <= 0 or r.h <= 0:
            if self.dragging == id:
                self.dragging = ""
            return res
        # each tab's width: " title " and "× " when closable, then a bar
        var widths: list[int] = []
        for t in titles:
            widths.append(text_width(t) + 2 + (2 if closable else 0))
        if focused:
            for k in range(len(self.evs)):
                var e = self.evs[k].clone()
                if self.used[k] or e.kind != "key" or e.action == "release" or e.mods != 0:
                    continue
                if e.key == "left":
                    res.selected = max(0, res.selected - 1)
                    self.used[k] = true
                elif e.key == "right":
                    res.selected = min(n - 1, res.selected + 1)
                    self.used[k] = true
        # the first tab shown: the remembered one, moved to show the
        # selected
        var first = __clamp(self.state.get(id + ".first").unwrap_or(0), 0, n - 1)
        var ts = titles.clone()
        for pass_ in range(2):
            if res.selected < first:
                first = res.selected
            var span = 0
            for i in range(first, res.selected + 1):
                span += widths[i] + 1
            while span > r.w and first < res.selected:
                span -= widths[first] + 1
                first += 1
            # room again (a wider bar, a shorter title): the tabs before
            # come back
            while first > 0 and span + widths[first - 1] + 1 <= r.w:
                first -= 1
                span += widths[first] + 1
            # the mouse reads the tabs as drawn: before its effect
            if pass_ == 0:
                var xs: list[int] = []
                var x = r.x
                for i in range(first, n):
                    xs.append(x)
                    x += widths[i] + 1
                for k in range(len(self.evs)):
                    var e = self.evs[k].clone()
                    if self.used[k] or e.kind != "mouse":
                        continue
                    if e.action == "press":
                        if self.dragging == id:
                            # its release went elsewhere: the drag ends
                            # with no move
                            self.dragging = ""
                        if e.button != "left" or not r.contains(e.x, e.y):
                            continue
                        var i = __tab_hit(xs, first, widths, e.x)
                        if i < 0:
                            continue
                        self.used[k] = true
                        if closable and e.x >= xs[i - first] + widths[i] - 2:
                            res.closed = i
                            continue
                        res.selected = i
                        self.dragging = id
                        self.state[id + ".drag_from"] = i
                        self.state[id + ".drag_to"] = i
                        var now = int(perf_counter() * 1000.0)
                        var last = self.state.get(id + ".click_tab").unwrap_or(-1)
                        var at = self.state.get(id + ".click_ms").unwrap_or(0)
                        if last == i and now - at < 400:
                            res.double = i
                            self.state[id + ".click_tab"] = -1
                        else:
                            self.state[id + ".click_tab"] = i
                            self.state[id + ".click_ms"] = now
                    elif self.dragging == id and e.action == "drag":
                        self.state[id + ".drag_to"] = __tab_drop(xs, first, widths, e.x)
                        self.used[k] = true
                    elif self.dragging == id and e.action == "move":
                        # no button held: the release went elsewhere
                        self.dragging = ""
                    elif self.dragging == id and e.action == "release":
                        self.used[k] = true
                        self.dragging = ""
                        var src = self.state.get(id + ".drag_from").unwrap_or(-1)
                        var to = __tab_drop(xs, first, widths, e.x)
                        if src >= 0 and src < n and to != src:
                            res.moved = src
                            res.to = to
                            res.selected = to
                            # a drag is not the first click of a double
                            self.state[id + ".click_tab"] = -1
                if res.moved >= 0:
                    # drawn in the new order
                    match ts.pop(res.moved):
                        case Some(m):
                            ts.insert(res.to, m)
                        case None:
                            pass
                    var w = widths.pop(res.moved).unwrap_or(0)
                    widths.insert(res.to, w)
        self.state[id + ".first"] = first
        var drag_from = self.state.get(id + ".drag_from").unwrap_or(-1) if self.dragging == id else -1
        var drag_to = self.state.get(id + ".drag_to").unwrap_or(-1) if self.dragging == id else -1
        var mark = Style(self.accent, -1, BOLD)
        var x = r.x
        for i in range(first, n):
            if x >= r.right():
                break
            var st = (self.sel_style if focused else Style(-1, -1, BOLD | UNDERLINE)) if i == res.selected else Style(-1, -1, DIM)
            if i == drag_from:
                st = Style(self.accent, -1, BOLD | REVERSE)
            var t = " " + ts[i] + " " + ("× " if closable else "")
            self.back.put(x, r.y, t, st, x, r.right())
            if i == drag_to and drag_to < drag_from:
                # lands before this tab
                if i == first:
                    self.back.set(x, r.y, "┃", 1, mark)
                else:
                    self.back.set(x - 1, r.y, "┃", 1, mark)
            x += widths[i]
            if x < r.right():
                var after = i == drag_to and drag_to > drag_from and drag_from >= 0
                self.back.set(
                    x,
                    r.y,
                    "┃" if after else "│",
                    1,
                    mark if after else Style(GRAY, -1, 0),
                )
            x += 1
        if first > 0:
            # tabs scrolled out on the left
            self.back.set(r.x, r.y, "<", 1, Style(GRAY, -1, 0))
        return res

    # ---- headless input and readback -----------------------------------

    def send(var self, spec: str, action: str = "press"):
        """Headless: queue a key for the next frame.

        spec: the key with its modifiers, as `Event.spec` writes it
        ("a", "ctrl+c", "shift+tab", "enter", "space").
        action: "press", "repeat" or "release".
        """
        var parts = spec.split("+")
        var name = parts[len(parts) - 1]
        if spec.ends_with("++"):
            name = "+"
        var mods = 0
        for i in range(len(parts) - 1):
            match parts[i]:
                case "ctrl":
                    mods = mods | CTRL
                case "alt":
                    mods = mods | ALT
                case "shift":
                    mods = mods | SHIFT
                case "super":
                    mods = mods | SUPER
                case _:
                    pass
        var text = ""
        if mods & (CTRL | ALT | SUPER) == 0:
            if name == "space":
                text = " "
            elif len(name) == 1:
                text = name.upper() if mods & SHIFT != 0 else name
        var ev = key_event(name, mods, text)
        ev.action = action
        self.injected.append(ev)

    def send_text(var self, s: str):
        """Headless: queue a key per character of a text.

        s: the text.
        """
        for g in graphemes(s):
            if g == " ":
                self.injected.append(key_event("space", 0, " "))
            else:
                self.injected.append(key_event(g, 0, g))

    def send_mouse(var self, action: str, button: str, x: int, y: int, mods: int = 0):
        """Headless: queue a mouse event.

        action: "press", "release", "drag" or "move".
        button: "left", "middle", "right", "none", "wheel_up",
        "wheel_down".
        x: the column.
        y: the row.
        mods: the modifiers.
        """
        self.injected.append(
            Event("mouse", mods = mods, x = x, y = y, button = button, action = action),
        )

    def send_paste(var self, text: str):
        """Headless: queue a paste.

        text: the text pasted.
        """
        self.injected.append(Event("paste", text = text))

    def resize(var self, w: int, h: int):
        """Headless: queue a resize.

        w: the new width.
        h: the new height.
        """
        self.injected.append(Event("resize", x = w, y = h))

    def send_bytes(var self, s: str):
        """Headless: queue the events of bytes as a terminal sends them
        (parsed as a real terminal's input, the bytes taken as complete).

        s: the bytes, as text.
        """
        self.parser.feed_str(s)
        var more = self.parser.parse(true)
        for e in move more:
            self.injected.append(e)

    def screen(var self) -> str:
        """The frame drawn so far, as text: its rows, trailing blanks left
        out (a wide cluster is written once).

        returns: the text.
        """
        self.__sync()
        return self.back.screen()

    def cell(self, x: int, y: int) -> str:
        """A cell of the frame drawn so far.

        x: its column.
        y: its row.
        returns: its cluster ("" for a wide cluster's second half).
        """
        return self.back.cell(x, y)

    def style_at(self, x: int, y: int) -> Style:
        """A cell's style in the frame drawn so far.

        x: its column.
        y: its row.
        returns: its style.
        """
        return self.back.style_at(x, y)

    def take_output(var self) -> str:
        """Headless: the bytes written since the last call.

        returns: the bytes.
        """
        var g = self.sink.lock()
        var s = g.get()
        g.set("")
        return s

    def output_sink(self) -> Arc[Mutex[str]]:
        """Headless: the shared text the output goes to (a test keeps it to
        read what the terminal wrote once dropped).

        returns: the sink, shared.
        """
        return self.sink.clone()

def __cut(gs: list[str], i: int, j: int) -> list[str]:
    """Clusters with a range left out.

    gs: the clusters.
    i: the first left out.
    j: the one after the last.
    returns: the others.
    """
    var out: list[str] = []
    for k in range(len(gs)):
        if k < i or k >= j:
            out.append(gs[k])
    return out

def __word_back(gs: list[str], cur: int) -> int:
    """The start of the word before a position (blanks skipped first).

    gs: the clusters.
    cur: the position.
    returns: the word's start.
    """
    var c = cur
    while c > 0 and gs[c - 1] == " ":
        c -= 1
    while c > 0 and gs[c - 1] != " ":
        c -= 1
    return c

def __word_forward(gs: list[str], cur: int) -> int:
    """The end of the word after a position (blanks skipped first).

    gs: the clusters.
    cur: the position.
    returns: the word's end.
    """
    var c = cur
    while c < len(gs) and gs[c] == " ":
        c += 1
    while c < len(gs) and gs[c] != " ":
        c += 1
    return c

def __new_terminal(
    headless: bool,
    w: int,
    h: int,
    truecolor: bool,
    mouse: bool,
    kitty: int,
) -> Terminal:
    """A terminal in its first state.

    headless: without a tty.
    w: its width.
    h: its height.
    truecolor: whether true colors are written as such.
    mouse: whether the mouse is reported.
    kitty: the kitty protocol's flags to ask for (0: none).
    returns: the terminal.
    """
    var t = Terminal(
        headless,
        max(1, w),
        max(1, h),
        new_buffer(w, h),
        new_buffer(w, h),
        Arc(Mutex("")),
        Atomic(BIG),
    )
    t.truecolor = truecolor
    t.mouse = mouse
    t.kitty_wanted = kitty
    if kitty <= 0:
        t.kitty = -1
    t.stack = [Region(Rect(0, 0, t.w, t.h), 0)]
    return t

def open_terminal(mouse: bool = true, kitty: int = 1) -> Terminal throws TermError:
    """The program's terminal, in raw mode on the alternate screen.

    True color is used when COLORTERM is `truecolor` or `24bit`, else
    the 256-color palette; PATTY_COLOR=256 or truecolor decides instead.
    The kitty keyboard protocol is asked for and turned on when the
    terminal answers (PATTY_KITTY=0 turns it off); everything works with
    the legacy keys too.

    mouse: report the mouse (clicks, drags, the wheel); without it the
    terminal's own selection works.
    kitty: the kitty protocol's flags to ask for (1: disambiguate the
    keys; 0: do not use it).
    returns: the terminal.
    throws TermError: stdin or stdout is not a terminal.
    """
    var ok = 0
    unsafe:
        ok = patty_open()
    if ok == 0:
        unsafe:
            raise TermError(patty_last_error())
    var sz = 0
    var ct = ""
    var pc = ""
    var pk = ""
    unsafe:
        sz = patty_size()
        ct = patty_env("COLORTERM")
        pc = patty_env("PATTY_COLOR")
        pk = patty_env("PATTY_KITTY")
    var w = sz / 65536 if sz > 0 else 80
    var h = sz % 65536 if sz > 0 else 24
    var truecolor = ct == "truecolor" or ct == "24bit"
    if pc == "256":
        truecolor = false
    elif pc == "truecolor" or pc == "24bit":
        truecolor = true
    var t = __new_terminal(false, w, h, truecolor, mouse, 0 if pk == "0" else kitty)
    t.__write(t.enter_sequence() + (QUERY if t.kitty == 0 else ""))
    t.__register()
    return t

def headless(
    width: int,
    height: int,
    truecolor: bool = true,
    mouse: bool = true,
    kitty: int = 1,
) -> Terminal:
    """A terminal without a tty: its input is what the program queues
    (`send`, `send_text`, `send_mouse`, `send_paste`, `send_bytes`,
    `resize`), its output is kept (`take_output`). It writes what a real
    one writes, the queries included.

    width: its width in cells.
    height: its height in rows.
    truecolor: whether true colors are written as such.
    mouse: whether the mouse is reported.
    kitty: the kitty protocol's flags to ask for (0: none).
    returns: the terminal.
    """
    var t = __new_terminal(true, width, height, truecolor, mouse, kitty)
    t.__write(t.enter_sequence() + (QUERY if t.kitty == 0 else ""))
    return t
