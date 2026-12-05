// The reference side of patty's emulator test: a script of operations run
// on alacritty_terminal 0.26 with patedit's render, history and select code
// (native/src/lib.rs before Phase 12's fifth step), printed at checkpoints.
use std::cell::RefCell;
use std::rc::Rc;
use alacritty_terminal::event::{Event, EventListener, WindowSize};
use alacritty_terminal::grid::{Dimensions, Scroll};
use alacritty_terminal::index::{Column, Line, Point, Side};
use alacritty_terminal::selection::{Selection, SelectionType};
use alacritty_terminal::term::cell::{Cell, Flags};
use alacritty_terminal::term::test::TermSize;
use alacritty_terminal::term::{Config, Term};
use alacritty_terminal::vte::ansi::{Color, CursorShape, NamedColor, Processor, Rgb, StdSyncHandler};

#[derive(Default)]
struct Shared { replies: String, title: String, clip: Vec<String>, size: (u16, u16) }
#[derive(Clone)]
struct Proxy(Rc<RefCell<Shared>>);
unsafe impl Send for Proxy {}
unsafe impl Sync for Proxy {}
fn palette(i: u8) -> Rgb {
    const BASE: [(u8, u8, u8); 16] = [(0,0,0),(205,49,49),(13,188,121),(229,229,16),(36,114,200),(188,63,188),(17,168,205),(229,229,229),(102,102,102),(241,76,76),(35,209,139),(245,245,67),(59,142,234),(214,112,214),(41,184,219),(255,255,255)];
    if i < 16 { let (r,g,b) = BASE[i as usize]; return Rgb { r, g, b }; }
    if i < 232 { let n = i - 16; let lv = |v: u8| if v == 0 { 0 } else { 55 + v * 40 }; return Rgb { r: lv(n / 36), g: lv((n / 6) % 6), b: lv(n % 6) }; }
    let g = 8 + (i - 232) * 10; Rgb { r: g, g, b: g }
}
impl EventListener for Proxy {
    fn send_event(&self, ev: Event) {
        let mut s = self.0.borrow_mut();
        match ev {
            Event::PtyWrite(t) => s.replies.push_str(&t),
            Event::Title(t) => s.title = t,
            Event::ResetTitle => s.title.clear(),
            Event::ClipboardStore(_, t) => s.clip.push(t),
            Event::ColorRequest(idx, f) => {
                let c = match idx { 256 => Rgb { r: 0xd0, g: 0xd0, b: 0xd0 }, 257 => Rgb { r: 0x1c, g: 0x1c, b: 0x1c }, _ => palette(idx as u8) };
                let r = f(c); s.replies.push_str(&r);
            },
            Event::TextAreaSizeRequest(f) => { let (c, l) = s.size; let r = f(WindowSize { num_lines: l, num_cols: c, cell_width: 8, cell_height: 16 }); s.replies.push_str(&r); },
            _ => {},
        }
    }
}
const RGB_BIT: i64 = 16777216;
fn rgb_int(c: Rgb) -> i64 { RGB_BIT | ((c.r as i64) << 16) | ((c.g as i64) << 8) | c.b as i64 }
fn color(c: Color, colors: &alacritty_terminal::term::color::Colors) -> (i64, bool) {
    match c {
        Color::Spec(rgb) => (rgb_int(rgb), false),
        Color::Indexed(i) => match colors[i as usize] { Some(rgb) => (rgb_int(rgb), false), None => (i as i64, false) },
        Color::Named(n) => {
            let i = n as usize;
            if i < 16 { return match colors[i] { Some(rgb) => (rgb_int(rgb), false), None => (i as i64, false) }; }
            match n { NamedColor::DimForeground => (-1, true), _ => if (n as usize) >= 259 && (n as usize) <= 266 { ((n as usize - 259) as i64, true) } else { (-1, false) } }
        },
    }
}
fn style(cell: &Cell, colors: &alacritty_terminal::term::color::Colors) -> (i64, i64, i64) {
    let (fg, dim) = color(cell.fg, colors);
    let (bg, _) = color(cell.bg, colors);
    let f = cell.flags;
    let mut a = 0;
    if f.contains(Flags::BOLD) { a |= 1; }
    if f.contains(Flags::DIM) || dim { a |= 2; }
    if f.contains(Flags::ITALIC) { a |= 4; }
    if f.intersects(Flags::ALL_UNDERLINES) { a |= 8; }
    if f.contains(Flags::INVERSE) { a |= 32; }
    if f.contains(Flags::STRIKEOUT) { a |= 64; }
    (fg, bg, a)
}
fn render(t: &Term<Proxy>) -> String {
    let content = t.renderable_content();
    let sel = content.selection;
    let offset = content.display_offset as i32;
    let colors = content.colors;
    let rows = t.screen_lines(); let cols = t.columns(); let grid = t.grid();
    let mut out = String::new();
    for r in 0..rows {
        if r > 0 { out.push('\n'); }
        let line = Line(r as i32 - offset);
        // patedit's render panicked here when the view was scrolled past
        // the history (alacritty raises the offset on a region's scroll
        // too): such a row is blank
        if line.0 < -(grid.history_size() as i32) { continue; }
        let row = &grid[line];
        let mut last = 0usize;
        for c in 0..cols {
            let cell = &row[Column(c)];
            let blank = (cell.c == ' ' || cell.c == '\0') && matches!(cell.bg, Color::Named(NamedColor::Background)) && !cell.flags.intersects(Flags::INVERSE | Flags::ALL_UNDERLINES);
            let selected = sel.map(|s| s.contains(Point::new(line, Column(c)))).unwrap_or(false);
            if !blank || selected { last = c + 1; }
        }
        let mut cur: Option<(i64, i64, i64)> = None;
        let mut c = 0usize;
        while c < last {
            let cell = &row[Column(c)];
            if cell.flags.intersects(Flags::WIDE_CHAR_SPACER | Flags::LEADING_WIDE_CHAR_SPACER) {
                c += 1;
                if cell.flags.contains(Flags::LEADING_WIDE_CHAR_SPACER) { cur = None; }
                continue;
            }
            let mut st = style(cell, colors);
            if sel.map(|s| s.contains(Point::new(line, Column(c)))).unwrap_or(false) { st.2 ^= 32; }
            if cell.flags.contains(Flags::HIDDEN) { st.0 = st.1; }
            if cur != Some(st) { out.push_str(&format!("\x01{},{},{},{}\x02", c, st.0, st.1, st.2)); cur = Some(st); }
            let ch = if cell.c == '\0' || cell.c == '\t' { ' ' } else { cell.c };
            out.push(if (ch as u32) < 0x20 || ch == '\x7f' { ' ' } else { ch });
            if let Some(zw) = cell.zerowidth() { for z in zw { out.push(*z); } }
            if cell.flags.contains(Flags::WIDE_CHAR) { cur = None; c += 2; } else { c += 1; }
        }
    }
    out
}
fn cursor(t: &Term<Proxy>) -> i64 {
    let c = t.renderable_content();
    if c.cursor.shape == CursorShape::Hidden { return -1; }
    let row = c.cursor.point.line.0 + c.display_offset as i32;
    if row < 0 || row >= t.screen_lines() as i32 { return -1; }
    row as i64 * 65536 + c.cursor.point.column.0 as i64
}
fn sgr(st: (i64, i64, i64)) -> String {
    let mut s = String::from("\x1b[0"); let (fg, bg, a) = st;
    for (bit, code) in [(1, "1"), (2, "2"), (4, "3"), (8, "4"), (32, "7"), (64, "9")] { if a & bit != 0 { s.push(';'); s.push_str(code); } }
    for (c, base) in [(fg, 38), (bg, 48)] {
        if c >= RGB_BIT { s.push_str(&format!(";{};2;{};{};{}", base, (c >> 16) & 255, (c >> 8) & 255, c & 255)); } else if c >= 0 { s.push_str(&format!(";{};5;{}", base, c)); }
    }
    s.push('m'); s
}
fn history(t: &Term<Proxy>) -> String {
    let colors = t.colors(); let grid = t.grid();
    let hist = grid.history_size() as i32; let rows = t.screen_lines() as i32; let cols = t.columns();
    let mut lines: Vec<String> = Vec::new(); let mut wrapped_prev = false;
    for l in -hist..rows {
        let row = &grid[Line(l)];
        let mut last = 0usize;
        for c in 0..cols { let cell = &row[Column(c)]; if !(cell.c == ' ' || cell.c == '\0') || !matches!(cell.bg, Color::Named(NamedColor::Background)) { last = c + 1; } }
        let wraps = row[Column(cols - 1)].flags.contains(Flags::WRAPLINE);
        if wraps { last = cols; }
        let mut s = String::new(); let mut cur: Option<(i64, i64, i64)> = None;
        for c in 0..last {
            let cell = &row[Column(c)];
            if cell.flags.intersects(Flags::WIDE_CHAR_SPACER | Flags::LEADING_WIDE_CHAR_SPACER) { continue; }
            let st = style(cell, colors);
            if cur != Some(st) { s.push_str(&sgr(st)); cur = Some(st); }
            let ch = if (cell.c as u32) < 0x20 { ' ' } else { cell.c }; s.push(ch);
            if let Some(zw) = cell.zerowidth() { for z in zw { s.push(*z); } }
        }
        if cur.is_some() { s.push_str("\x1b[0m"); }
        if wrapped_prev { if let Some(p) = lines.last_mut() { p.push_str(&s); } } else { lines.push(s); }
        wrapped_prev = wraps;
    }
    while lines.last().map(|l| l.replace("\x1b[0m", "").trim().is_empty()).unwrap_or(false) { lines.pop(); }
    let mut out = lines.join("\r\n"); if !out.is_empty() { out.push_str("\r\n"); }
    out
}
fn esc(s: &str) -> String {
    let mut o = String::new();
    for ch in s.chars() { if (ch as u32) < 0x20 || ch == '\x7f' { o.push_str(&format!("\\x{:02x}", ch as u32)); } else if ch == '\\' { o.push_str("\\\\"); } else { o.push(ch); } }
    o
}
fn unhex(h: &str) -> Vec<u8> { (0..h.len() / 2).map(|i| u8::from_str_radix(&h[2 * i..2 * i + 2], 16).unwrap()).collect() }
fn main() {
    let path = std::env::args().nth(1).unwrap();
    let text = std::fs::read_to_string(path).unwrap();
    let mut out = String::new();
    let mut term: Option<Term<Proxy>> = None; let mut proc: Processor<StdSyncHandler> = Processor::new();
    let mut shared = Rc::new(RefCell::new(Shared::default()));
    let mut anchor: Option<Point> = None;
    for line in text.lines() {
        let w: Vec<&str> = line.split(' ').collect();
        match w[0] {
            "N" => {
                let (c, r, h): (usize, usize, usize) = (w[1].parse().unwrap(), w[2].parse().unwrap(), w[3].parse().unwrap());
                shared = Rc::new(RefCell::new(Shared::default())); shared.borrow_mut().size = (c as u16, r as u16);
                let config = Config { scrolling_history: h, kitty_keyboard: true, ..Config::default() };
                term = Some(Term::new(config, &TermSize::new(c, r), Proxy(shared.clone())));
                proc = Processor::new(); anchor = None;
                out.push_str(&format!("# {}\n", line));
            },
            "F" => { let b = unhex(w.get(1).copied().unwrap_or("")); proc.advance(term.as_mut().unwrap(), &b); },
            "Y" => { proc.stop_sync(term.as_mut().unwrap()); },
            "R" => { let (c, r): (usize, usize) = (w[1].parse().unwrap(), w[2].parse().unwrap()); shared.borrow_mut().size = (c as u16, r as u16); term.as_mut().unwrap().resize(TermSize::new(c, r)); },
            "S" => { let (d, b): (i32, i32) = (w[1].parse().unwrap(), w[2].parse().unwrap()); let t = term.as_mut().unwrap(); if b != 0 { t.scroll_display(Scroll::Bottom); } else if d != 0 { t.scroll_display(Scroll::Delta(d)); } },
            "L" => {
                let (action, col, row): (i64, i64, i64) = (w[1].parse().unwrap(), w[2].parse().unwrap(), w[3].parse().unwrap());
                let t = term.as_mut().unwrap();
                let off = t.grid().display_offset() as i32; let cols = t.columns() as i64;
                let p = Point::new(Line(row as i32 - off), Column(col.clamp(0, cols - 1) as usize));
                match action {
                    0 => { anchor = Some(p); t.selection = Some(Selection::new(SelectionType::Simple, p, Side::Left)) },
                    1 => match (anchor, t.selection.as_ref().map(|s| s.ty)) {
                        (Some(a), Some(SelectionType::Simple)) => { let (sa, sp) = if p < a { (Side::Right, Side::Left) } else { (Side::Left, Side::Right) }; let mut s = Selection::new(SelectionType::Simple, a, sa); s.update(p, sp); t.selection = Some(s); },
                        _ => { if let Some(s) = t.selection.as_mut() { s.update(p, Side::Right); } },
                    },
                    3 => t.selection = Some(Selection::new(SelectionType::Semantic, p, Side::Left)),
                    4 => t.selection = Some(Selection::new(SelectionType::Lines, p, Side::Left)),
                    _ => t.selection = None,
                }
            },
            "C" => {
                let t = term.as_ref().unwrap();
                let mut s = shared.borrow_mut();
                out.push_str(&format!("render\n{}\n", esc(&render(t))));
                out.push_str(&format!("cursor {} mode {} offset {} hist {}\n", cursor(t), t.mode().bits(), t.grid().display_offset(), t.grid().history_size()));
                out.push_str(&format!("replies {}\n", esc(&s.replies))); s.replies.clear();
                out.push_str(&format!("title {}\n", esc(&s.title)));
                let clip = s.clip.pop().unwrap_or_default(); s.clip.clear();
                out.push_str(&format!("clip {}\n", esc(&clip)));
                out.push_str(&format!("selection {}\n", esc(&t.selection_to_string().unwrap_or_default())));
            },
            "H" => { let t = term.as_ref().unwrap(); out.push_str(&format!("history {}\n", esc(&history(t)))); },
            _ => {},
        }
    }
    print!("{}", out);
}
