# patty

Terminal user interfaces for pat programs: a grid of cells drawn by
diff, immediate-mode widgets, the input of modern terminals (kitty
keyboard protocol, SGR mouse, bracketed paste) with everything working
on legacy keys too, so it runs locally, in tmux and over mosh. Written
in pat; a small native library makes the few calls pat's FFI cannot
(raw mode, the window's size, signals).

```pat
from patty.term import open_terminal, TermError

def main() throws TermError:
    """A list, q quits.

    throws TermError: stdin or stdout is not a terminal.
    """
    var t = open_terminal()
    var names = ["one", "two", "three"]
    var sel = 0
    while t.frame():
        with b = t.block("Pick one"):
            sel = t.list("names", names, sel)
            t.label("selected: " + names[sel])
        if t.key("q"):
            t.quit()
```

`examples/demo.pat` in tmux (80x22), captured with `tmux capture-pane -p`
after moving down the list and typing a name:

```
┌ Files ───────────────┐│ Widgets │ Table │ About │
│  main.pat            ││┌ Widgets ────────────────────────────────────────────┐
│  term.pat            │││Selected: buffer.pat                                 │
│> buffer.pat          │││                                                     │
│  input.pat           │││Name: Ada                                            │
│  width.pat           │││hello, Ada!                                          │
│  layout.pat          │││                                                     │
│  style.pat           │││█████████████████████████55%█▏░░░░░░░░░░░░░░░░░░░░░░░│
│  README.md           │││                                                     │
│  日本語.txt          │││patty draws a grid of cells and writes only the cells│
│  emoji 🎉.md         │││that change, inside one synchronized update. Wide    │
│                      │││characters (日本語, 🎉) take two cells, combining    │
│                      │││marks (é) none.                                      │
│                      │││[ Reset ] [ Quit ]                                   │
│                      │││                                                     │
│                      │││                                                     │
│                      │││                                                     │
│                      │││                                                     │
│                      │││                                                     │
│                      │││                                                     │
└──────────────────────┘│└─────────────────────────────────────────────────────┘
Tab: focus   drag the border: resize   c: copy   q: quit
```

## Use it

In your project's `pat.toml` (pat 0.7.4 or later):

```toml
[dependencies]
patty = { github = "pat-language/patty", tag = "v0.1.0" }
```

pat fetches it on the next build and records the commit in `pat.lock`.

## How it works

The program owns the loop. `frame()` writes the frame drawn so far,
reads the terminal's events and begins the next frame; it returns
`false` once the program called `quit()`, Ctrl-C was pressed
(`ctrl_c_quits`, on by default) or the input ended. It waits for input
up to `wait_ms` (250 ms) when nothing happens, not at all right after a
frame that had events (so their effect shows at once) or after
`request_redraw()`.

A widget draws and answers at once: `list` returns the selected index
after this frame's keys and clicks, `input` the text after this frame's
typing, `button` whether it was pressed. The program's state is its own
variables: no callbacks, no retained widget tree. A widget that keeps
something between frames (a list's scroll offset, an input's cursor)
keeps it by its id.

A container returns a guard: bound by `with`, the block's widgets go
inside it, and the guard's drop closes it.

```pat
with outer = t.split_rows([fraction(1), fixed(1)]):
    with s = t.drag_split("side", side):  # two parts, a border to drag
        side = s.size
        with b = t.block("Files"):
            sel = t.list("files", files, sel)
        with main = t.column():
            tab = t.tabs("tabs", ["a.pat", "b.pat"], tab, true).selected
            name = t.input("name", name, placeholder = "your name")
            t.gauge(progress, "copying")
    t.label("status line")
```

Inside a column (the screen, a block's inside) each widget takes the
rows it needs from the top down (`height = 0` takes the rows left);
inside a row, the columns it needs from the left, a column apart; inside
a split, the next part. A widget or container given `rect = ...` takes
that rectangle instead.

### Rendering

Two grids of cells (a grapheme cluster, its colors, its attributes): the
one the terminal shows and the one being drawn. Each frame writes only
the cells that differ, moving the cursor only over runs of unchanged
cells (CUP, CUF on the same row, CR LF to the next row's start),
changing the style only where it changes (an attribute turned off
resets), all inside one synchronized update (DEC mode 2026), so the
terminal shows the frame at once. A frame where nothing changed writes
nothing. A resize, or a continue after a stop, redraws every cell.

A grapheme cluster is drawn in the cells its width says: 2 for East
Asian wide characters and emoji pictures (a family joined by U+200D, a
flag, a skin-tone modifier, an emoji with U+FE0F), 0 for combining marks
(they join the character before them), 1 otherwise. Writing over half of
a wide cluster blanks its other half; a wide cluster that does not fit
before the right edge is a space. After a cluster of several characters
the next cell is placed with an explicit cursor move, in case the
terminal counts its width otherwise. The width tables come from Unicode
17 (`tools/gen_width.py` generates `src/unitable.pat`).

### Restoration

The terminal is restored — raw mode off, the alternate screen left, the
mouse, paste, focus and kitty modes turned off, the pen reset, the
cursor shown — when:

- the `Terminal` drops: the end of `main`, or a declared error
  unwinding out of the function that owns it;
- the program ends any other way (`exit()`, a panic): the native
  library's `atexit` handler;
- SIGTERM, SIGHUP, SIGINT or SIGQUIT arrive: their handler restores,
  then the signal's default action ends the program;
- SIGTSTP arrives (`kill -TSTP`; Ctrl-Z itself is a key in raw mode,
  see `suspend()`): restored, stopped, raw mode and the screen back on
  `fg`.

While the terminal is raw, stderr (when it is the terminal) goes to a
pipe and is written out once the terminal is restored: an `eprint`
does not scribble over the screen, and a panic's report shows after the
program's screen instead of being lost with it.

## Protocols and fallbacks

| | used when | fallback |
|---|---|---|
| true color (`38;2;r;g;b`) | `COLORTERM` is `truecolor` or `24bit` | the nearest of the 256-color palette (cube or gray ramp); `PATTY_COLOR=256` or `truecolor` decides instead |
| synchronized output (mode 2026) | always | a terminal without it ignores the mode (the frame is still written whole, in one `write`) |
| kitty keyboard protocol | the terminal answers `CSI ? u`; patty then pushes flags 1 (disambiguate) and pops them at the end | legacy keys: decided by the DA1 answer, never by a timeout, and nothing waits for it. `open_terminal(kitty = 0)` or `PATTY_KITTY=0` turns it off |
| legacy keys | always parsed: characters, C0 controls (ctrl+letter), ESC as alt, VT/xterm sequences with xterm's modifiers (`CSI 1;5A`), SS3, `CSI n ~` | — |
| xterm modifyOtherKeys | parsed when it comes (`CSI 27;m;c~`: tmux's `extended-keys`) | not asked for |
| SGR mouse (1006, button-event tracking 1002) | always (`open_terminal(mouse = false)` leaves the mouse to the terminal's own selection) | X10 reports are parsed too |
| any-motion mouse (1003) | while the program asks, `t.mouse_motion(true)`; the restore sequence turns it off | moves are not reported (mosh passes none) |
| bracketed paste (2004) | always | a terminal without it sends the paste as keys |
| focus events (1004) | always | none come |
| OSC 52 clipboard (`copy`) | always written | ignored where unsupported; in tmux, `set -g set-clipboard on` |
| OSC 8 hyperlinks (`put_link`) | written around the link's cells | terminals without them ignore the sequence; tmux 3.4+ passes them on (older tmux drops them), mosh drops them |
| window size | `ioctl(TIOCGWINSZ)`, SIGWINCH | 80x24 |

A lone ESC is the Escape key once the bytes stop (a sequence cut between
reads waits 30 ms for its rest). With the kitty protocol, Escape comes
as `CSI 27 u` and the ambiguity is gone.

mosh passes none of the kitty protocol: there, as in a terminal without
it, every key is a legacy one — ctrl+i is tab, ctrl+m is enter, ctrl+h
backspace, ctrl+shift+letter is ctrl+letter, Escape followed at once by a
key reads as alt+key. `examples/keys.pat` shows what a chain of
terminals lets through (below).

## The interface

### `patty.term`

| | |
|---|---|
| `open_terminal(mouse = true, kitty = 1) -> Terminal throws TermError` | the program's terminal (raw, alternate screen) |
| `headless(w, h, truecolor = true, mouse = true, kitty = 1) -> Terminal` | a terminal without a tty (tests) |
| `t.frame() -> bool` | write, read events, begin the next frame |
| `t.quit()`, `t.request_redraw()`, `t.suspend()` | end the loop; next frame at once; stop as Ctrl-Z does |
| `t.wait_ms`, `t.ctrl_c_quits`, `t.tab_focus`, `t.sel_style`, `t.border_style`, `t.accent` | settings |
| `t.field_bg`, `t.field_bg_focused` | a text field's background, unfocused and focused |
| `t.colors` | a color scheme (18 colors: default text, default background, palette 0-15) applied to every cell when the frame is written; empty for the terminal's own |
| `t.events() -> list[Event]` | this frame's events |
| `t.key(spec) -> bool` | a key pressed that no widget took (`"q"`, `"ctrl+s"`, `"alt+shift+left"`) |
| `t.clicked(rect) -> bool` | a left press inside a rectangle |
| `t.take_events(kind, rect) -> list[Event]` | the events of a kind no widget took, taken (a program routing input itself); mouse events inside `rect` only |
| `t.focused(id)`, `t.set_focus(id)` | the focus (Tab and Shift-Tab move it, a click sets it) |
| `t.area()`, `t.region()`, `t.size()` | the screen, the innermost container's inside, the size |
| `t.copy(text)`, `t.set_title(title)` | OSC 52 clipboard, window title |
| `t.put_link(x, y, text, url, style)` | a text as an OSC 8 hyperlink (clickable where the terminal supports it; plain text elsewhere) |
| `t.wake_fd() -> int` | a descriptor whose write wakes the loop (another thread's news: a terminal emulator's output, a file watcher); -1 headless |
| containers (guards) | |
| `t.block(title, rect, height, focused) -> Scope` | a border and a title; `.rect` is the inside |
| `t.column(width)`, `t.row(height)`, `t.at(rect)` | widgets top down; side by side; over a rectangle |
| `t.split_rows(sizes, gap)`, `t.split_cols(sizes, gap)` | parts of `fixed(n)`, `percent(p)`, `fraction(k)` |
| `t.drag_split(id, size, rows) -> Scope` | two parts, the border dragged by the mouse; `.size` after the drag; size 0 hides the first part |
| `t.drag_split_ratio(id, ratio, rows) -> Scope` | the same with a ratio; `.ratio` |
| widgets | |
| `t.label(text, style)` | one line |
| `t.paragraph(text, style, wrap_lines, height, scroll) -> int` | wrapped text; its line count |
| `t.list(id, items, selected, height, style) -> int` | the selection (arrows, page keys, home, end, click, wheel) |
| `t.table(id, header, rows, widths, selected, height) -> int` | the selected row |
| `t.input(id, value, width, placeholder) -> str` | a line of text (editing keys, paste, click) |
| `t.gauge(fraction, label, color, width)` | a progress bar (eighth blocks) |
| `t.button(text) -> bool` | pressed this frame (click, or enter/space when focused) |
| `t.tabs(id, titles, selected, closable) -> Tabs` | `.selected`, `.closed` (the tab whose × was clicked, -1), `.double` (the tab whose title was double-clicked, -1), `.moved` and `.to` (the tab dragged by its title and dropped, and the index it takes; -1) |
| custom drawing | |
| `t.put(x, y, text, style) -> int` | text at a place relative to the innermost container, clipped to it; its width |
| `t.fill(style, g)`, `t.set_cursor(x, y)`, `t.space(n)` | fill the container; show the cursor there; skip rows or columns |
| `t.mouse_motion(on)` | report the mouse's moves without a button held (mode 1003), until turned off |
| headless | |
| `t.send(spec, action)`, `t.send_text(s)`, `t.send_mouse(action, button, x, y, mods)`, `t.send_paste(text)`, `t.resize(w, h)` | events for the next frame |
| `t.send_bytes(s)` | bytes as a terminal sends them, through the parser |
| `t.flush()`, `t.take_output() -> str`, `t.output_sink()` | write the frame now; the bytes written; the output, shared (read it after the terminal drops) |
| `t.screen() -> str`, `t.cell(x, y)`, `t.style_at(x, y)` | the frame as text (rows, trailing blanks left out), a cell, its style |

### `patty.style`, `patty.layout`, `patty.input`, `patty.width`

- `Style(fg, bg, attrs)` (`with_fg`, `with_bg`, `with_attrs`); colors are
  ints: `DEFAULT` (-1), 0-255 (the palette, `RED`, `BRIGHT_BLUE`, ...),
  `rgb(r, g, b)`; attributes `BOLD | DIM | ITALIC | UNDERLINE | BLINK |
  REVERSE | STRIKE`; `nearest_256(c)`.
- `Rect(x, y, w, h)` (`contains`, `inner`, `intersect`, `right`,
  `bottom`); `fixed(n)`, `percent(p)`, `fraction(k)`; `split_rows`,
  `split_cols`, `split_lengths`.
- `Event`: `kind` (`key`, `mouse`, `paste`, `resize`, `focus`, `blur`),
  `key` (the character typed, or `enter`, `tab`, `backspace`, `esc`,
  `space`, `up`, ..., `f1`-`f35`), `mods` (`SHIFT | ALT | CTRL | SUPER |
  HYPER | META`), `text`, `x`, `y`, `button`, `action` (`press`,
  `repeat`, `release`, `drag`, `move`), `via` (`legacy`, `kitty`,
  `xterm`, `sgr`, `x10`, `bracketed`) and `raw` (the bytes it came as,
  escaped). `e.spec()` is `"ctrl+alt+shift+super+name"`; `str(e)` the
  short form the tests compare (`key ctrl+up`, `mouse press left 3,4`,
  `paste "hi"`). `Parser` turns bytes into events.
- `graphemes(s)`, `grapheme_width(g)`, `text_width(s)`, `truncate(s, w)`.

### `patty.vt` — a terminal emulator

`new_vt(cols, rows, history)` is a terminal a program draws on (patedit
runs one per terminal tab, over pat's `std.pty`): `feed(bytes)` takes
the program's output; `render()` gives the visible cells as styled runs
(a line per row, each run `\x01col,fg,bg,attrs\x02text`, colors and
attributes as `patty.style`'s), `cursor()`, `mode` (the modes the
program set: mouse reporting, bracketed paste, the kitty keyboard
flags, the alternate screen); `take_replies()` the reports the program
asked for (DA, DSR, DECRQM, the window size, color queries answered
with `set_theme`'s colors), to write back to it; `title`,
`take_clipboard()` (OSC 52); `resize`, `scroll` through the history,
`select` and `selection()`, `history()` (the lines as text with SGR,
what a new session shows above itself); synchronized updates (DEC mode
2026) are held until their end (`syncing()`, `tick()` applies one held
past 150 ms).

It does what alacritty_terminal 0.26 does, cell for cell:
`tools/vt_replay` runs a script of output, resizes, scrolls and
selections through both and compares every checkpoint (`diff.sh`;
`fuzz.py` writes random scripts, `minimize.py` shrinks one that
differs; the Rust side, `alac/`, builds against alacritty with two of
its bugs patched by `alac/vendor.sh`: a row reset that leaves a widened
row's old background, and vte dropping the characters after a UTF-8
character completed across two reads when an invalid byte follows).
2,440 random scripts and recorded streams (vim, less, top, ls, 13.6 MB
of `git log -p --color`) read the same, but for one deliberate
difference: an emoji modifier (skin tone) joins its emoji in one wide
cell, as the programs that measure text widths expect, where alacritty
gives it two cells of its own. A git log feeds at about 25 MB/s (an
M-series Mac), alacritty's 80.

## Testing

`cd tests && pat test` runs the headless tests: the bytes of each
frame (the second frame writes only what changed, styles, the 256-color
fallback), wide and combining clusters, the restore sequence written on
drop (with and without the kitty protocol, and when an error unwinds),
the kitty negotiation, every widget and container as text snapshots,
mouse-dragged splits, tabs, focus, resize, and the parser on legacy,
xterm, kitty, SGR and X10 sequences, pastes and sequences cut between
reads.

```pat
var t = headless(20, 3)
var sel = 0
t.send("down")
assert t.frame()
sel = t.list("l", ["a", "b", "c"], sel)
assert sel == 1
assert t.screen() == "  a\n> b\n  c"
```

`examples/keys.pat` logs every event with how it came and its bytes,
for a chain of terminals (`pat run keys.pat log.txt` also writes the log
to a file; Ctrl-Q quits). In tmux 3.8 (no kitty protocol there):

```
patty keys   90x16   kitty protocol: off (legacy keys)   true color   Ctrl-Q quits
┌ events (newest last) ──────────────────────────────────────────────────────────────────┐
│    1 legacy key a    raw a                                                             │
│    2 legacy key ctrl+a    raw \x01                                                     │
│    3 legacy key alt+x    raw \x1bx                                                     │
│    4 legacy key up    raw \x1b[A                                                       │
│    5 legacy key shift+up    raw \x1b[1;2A                                              │
│    6 legacy key ctrl+left    raw \x1b[1;5D                                             │
│    7 legacy key f5    raw \x1b[15~                                                     │
│    8 legacy key alt+tab    raw \x1b\x09                                                │
│    9 legacy key shift+tab    raw \x1b[Z                                                │
│   10 sgr    mouse press left 9,4    raw \x1b[<0;10;5M                                  │
│   11 bracketed paste "pasted\ntext"    raw \x1b[200~pasted\x0atext\x1b[201~            │
│                                                                                        │
│                                                                                        │
└────────────────────────────────────────────────────────────────────────────────────────┘
```

(8: Escape then Tab sent together read as alt+tab, the legacy
ambiguity.)

## Layout of the repository

- `src/term.pat` (the terminal, the loop, containers, widgets),
  `src/buffer.pat` (the cell grid and the diff), `src/input.pat` (events
  and the parser), `src/width.pat` and `src/unitable.pat` (clusters and
  widths), `src/style.pat`, `src/layout.pat`.
- `native/`: the native library, a Rust crate without dependencies:
  termios saved and made raw (`cfmakeraw`), `ioctl(TIOCGWINSZ)` (a
  variadic call pat's FFI cannot make), signal handlers, the `atexit`
  restore, `poll`/`read` with a timeout, stderr held while raw.
  `pat.toml`'s `[native]` section names it; pat builds it with cargo,
  links its static library into compiled programs and loads its shared
  library in `pat run` and `pat test`.
- `examples/demo.pat` (every widget), `examples/keys.pat` (the event
  log): `cd examples && pat run demo.pat`, or `patc demo.pat -o demo.bin`.
- `tests/`: the headless tests.
- `src/vt.pat`: the terminal emulator.
- `tools/gen_width.py`: the width tables from Python's `unicodedata`.
- `tools/vt_replay/`: the emulator compared with alacritty_terminal.

## Limits (v1)

- macOS and Linux (termios); no Windows console.
- The terminal is stdin/stdout (not `/dev/tty`): a program whose stdin
  or stdout is redirected cannot open it (`TermError`).
- Colors: true color or the 256-color palette; no 16-color mode (a
  terminal with only 16 colors shows the palette's first 16 for
  indices 0-15 and approximations elsewhere).
- The width of a cluster is its first character's (with the VS16 and
  flag rules): no Prepend characters, no per-terminal width quirks;
  Indic spacing marks count 0.
- Widgets: no multi-line text area (an editor draws its buffer with
  `put` and `set_cursor`), no scrollable container, no popups or
  layering; the list and table items are plain strings (styled spans
  through `put`).
- The input field's word motions split at spaces only.
- A drag split has two parts (nest them for more); its border is one
  cell, also when the first part is hidden.
- Mouse motion without a button (mode 1003) is not asked for.
- Each frame clears the grid being drawn: a program redraws everything
  each frame (the diff keeps the writes small).

## License

Licensed under either of

- Apache License, Version 2.0 ([LICENSE-APACHE](LICENSE-APACHE) or
  <http://www.apache.org/licenses/LICENSE-2.0>)
- MIT license ([LICENSE-MIT](LICENSE-MIT) or
  <http://opensource.org/licenses/MIT>)

at your option.

### Contribution

Unless you explicitly state otherwise, any contribution intentionally
submitted for inclusion in the work by you, as defined in the Apache-2.0
license, shall be dual licensed as above, without any additional terms or
conditions.
