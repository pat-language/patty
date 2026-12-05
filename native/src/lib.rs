//! patty's native library: the terminal calls pat's FFI cannot make by
//! itself, behind a C interface the pat package's externs call
//! (src/term.pat).
//!
//! - raw mode: the terminal's settings (a `termios`, whose layout differs
//!   between systems) are saved here, made raw by the C library's
//!   `cfmakeraw`, and put back on `patty_close`;
//! - the window's size: `ioctl(TIOCGWINSZ)`, a variadic C function;
//! - signals: SIGWINCH and SIGCONT set flags `patty_flags` reads; SIGTERM,
//!   SIGHUP, SIGINT and SIGQUIT restore the terminal (the escape sequence
//!   the pat side registered, then the saved settings) before the
//!   signal's default action; SIGTSTP restores it, stops, and enters raw
//!   mode again when continued;
//! - an `atexit` handler restores the terminal when the program ends
//!   without closing it (`exit()`, an uncaught error, a panic);
//! - reading stdin with a timeout (`poll` then `read`) and writing stdout
//!   whole;
//! - stderr held in a pipe while the terminal is raw (when it is the
//!   terminal), written out once it is restored: a panic's report shows
//!   after the program's screen, not lost on it.
//!
//! The escape sequences themselves (alternate screen, mouse, paste, the
//! kitty keyboard protocol) are the pat side's: it hands them over with
//! `patty_set_sequences` so a signal handler can write them.

use std::cell::RefCell;
use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicUsize, Ordering};

const SIGHUP: c_int = 1;
const SIGINT: c_int = 2;
const SIGQUIT: c_int = 3;
const SIGTERM: c_int = 15;
#[cfg(target_os = "macos")]
const SIGTSTP: c_int = 18;
#[cfg(not(target_os = "macos"))]
const SIGTSTP: c_int = 20;
#[cfg(target_os = "macos")]
const SIGCONT: c_int = 19;
#[cfg(not(target_os = "macos"))]
const SIGCONT: c_int = 18;
const SIGWINCH: c_int = 28;
#[cfg(target_os = "macos")]
const SIGSTOP: c_int = 17;
#[cfg(not(target_os = "macos"))]
const SIGSTOP: c_int = 19;
const SIG_DFL: usize = 0;
const TCSANOW: c_int = 0;
const TCSAFLUSH: c_int = 2;
const POLLIN: i16 = 1;
#[cfg(target_os = "macos")]
const TIOCGWINSZ: u64 = 0x4008_7468;
#[cfg(not(target_os = "macos"))]
const TIOCGWINSZ: u64 = 0x5413;
#[cfg(target_os = "macos")]
type NfdsT = u32;
#[cfg(not(target_os = "macos"))]
type NfdsT = u64;

#[repr(C)]
struct PollFd {
    fd: c_int,
    events: i16,
    revents: i16,
}

extern "C" {
    fn tcgetattr(fd: c_int, t: *mut c_void) -> c_int;
    fn tcsetattr(fd: c_int, act: c_int, t: *const c_void) -> c_int;
    fn cfmakeraw(t: *mut c_void);
    fn isatty(fd: c_int) -> c_int;
    fn ioctl(fd: c_int, req: u64, ...) -> c_int;
    fn poll(fds: *mut PollFd, n: NfdsT, timeout: c_int) -> c_int;
    fn read(fd: c_int, buf: *mut c_void, n: usize) -> isize;
    fn write(fd: c_int, buf: *const c_void, n: usize) -> isize;
    fn signal(sig: c_int, handler: usize) -> usize;
    fn raise(sig: c_int) -> c_int;
    fn atexit(f: extern "C" fn()) -> c_int;
    fn pipe(fds: *mut c_int) -> c_int;
    fn dup(fd: c_int) -> c_int;
    fn dup2(fd: c_int, to: c_int) -> c_int;
    fn close(fd: c_int) -> c_int;
    fn fcntl(fd: c_int, cmd: c_int, ...) -> c_int;
}

const F_SETFL: c_int = 4;
#[cfg(target_os = "macos")]
const O_NONBLOCK: c_int = 0x4;
#[cfg(not(target_os = "macos"))]
const O_NONBLOCK: c_int = 0x800;

// stderr while the terminal is raw: a pipe (what the program writes
// there would scribble over the screen, and a panic's report would be
// lost with the alternate screen); written to the real stderr once the
// terminal is restored. A full pipe drops further writes (64 KB).
static ERR_SAVED: AtomicI32 = AtomicI32::new(-1);
static ERR_PIPE: AtomicI32 = AtomicI32::new(-1);

fn capture_stderr() {
    unsafe {
        if isatty(2) == 0 || ERR_SAVED.load(Ordering::SeqCst) >= 0 {
            return;
        }
        let mut fds: [c_int; 2] = [-1, -1];
        if pipe(fds.as_mut_ptr()) != 0 {
            return;
        }
        fcntl(fds[0], F_SETFL, O_NONBLOCK);
        fcntl(fds[1], F_SETFL, O_NONBLOCK);
        let saved = dup(2);
        if saved < 0 || dup2(fds[1], 2) < 0 {
            close(fds[0]);
            close(fds[1]);
            if saved >= 0 {
                close(saved);
            }
            return;
        }
        close(fds[1]);
        ERR_PIPE.store(fds[0], Ordering::SeqCst);
        ERR_SAVED.store(saved, Ordering::SeqCst);
    }
}

/// Put stderr back and write what the program wrote there meanwhile.
/// Async-signal-safe.
fn release_stderr() {
    let saved = ERR_SAVED.swap(-1, Ordering::SeqCst);
    if saved < 0 {
        return;
    }
    let p = ERR_PIPE.swap(-1, Ordering::SeqCst);
    unsafe {
        dup2(saved, 2);
        close(saved);
        let mut buf = [0u8; 4096];
        loop {
            let n = read(p, buf.as_mut_ptr() as *mut c_void, buf.len());
            if n <= 0 {
                break;
            }
            let mut off = 0usize;
            while off < n as usize {
                let w = write(2, buf[off..].as_ptr() as *const c_void, n as usize - off);
                if w <= 0 {
                    break;
                }
                off += w as usize;
            }
        }
        close(p);
    }
}

// A termios is at most 72 bytes (macOS) or 60 (Linux): 512 is room
// enough on any system.
static mut SAVED: [u64; 64] = [0; 64];
static mut RAW: [u64; 64] = [0; 64];
static IS_RAW: AtomicBool = AtomicBool::new(false);
static AT_EXIT: AtomicBool = AtomicBool::new(false);
static RESIZED: AtomicBool = AtomicBool::new(false);
static CONTINUED: AtomicBool = AtomicBool::new(false);

// The sequences a signal handler writes: fixed buffers, no allocation.
const SEQ_CAP: usize = 1024;
static mut ENTER: [u8; SEQ_CAP] = [0; SEQ_CAP];
static ENTER_LEN: AtomicUsize = AtomicUsize::new(0);
static mut RESTORE: [u8; SEQ_CAP] = [0; SEQ_CAP];
static RESTORE_LEN: AtomicUsize = AtomicUsize::new(0);

thread_local! {
    static LAST_ERROR: RefCell<CString> = RefCell::new(CString::default());
    static ENV_OUT: RefCell<CString> = RefCell::new(CString::default());
}

fn set_error(msg: impl Into<String>) {
    let s = msg.into().replace('\0', " ");
    LAST_ERROR.with(|e| *e.borrow_mut() = CString::new(s).unwrap_or_default());
}

fn text(p: *const c_char) -> Vec<u8> {
    if p.is_null() {
        return Vec::new();
    }
    unsafe { CStr::from_ptr(p) }.to_bytes().to_vec()
}

/// Write all of `bytes` to stdout (async-signal-safe: `write` only).
fn write_all(bytes: &[u8]) -> bool {
    let mut off = 0;
    while off < bytes.len() {
        let n = unsafe { write(1, bytes[off..].as_ptr() as *const c_void, bytes.len() - off) };
        if n < 0 {
            let e = std::io::Error::last_os_error().raw_os_error().unwrap_or(0);
            if e == 4 || e == 35 || e == 11 {
                // EINTR, EAGAIN (macOS 35, Linux 11): wait until writable
                let mut p = PollFd { fd: 1, events: 4, revents: 0 };
                unsafe { poll(&mut p, 1, 100) };
                continue;
            }
            return false;
        }
        off += n as usize;
    }
    true
}

fn write_seq(buf: *const u8, len: usize) {
    if len > 0 {
        let s = unsafe { std::slice::from_raw_parts(buf, len) };
        write_all(s);
    }
}

/// Leave raw mode in a hurry: the restore sequence, then the saved
/// settings. Async-signal-safe.
fn emergency_restore() {
    if IS_RAW.swap(false, Ordering::SeqCst) {
        write_seq(std::ptr::addr_of!(RESTORE) as *const u8, RESTORE_LEN.load(Ordering::SeqCst));
        unsafe { tcsetattr(0, TCSAFLUSH, std::ptr::addr_of!(SAVED) as *const c_void) };
        release_stderr();
    }
}

/// Enter raw mode again (after a stop): the raw settings, then the enter
/// sequence. Async-signal-safe.
fn reenter() {
    unsafe { tcsetattr(0, TCSANOW, std::ptr::addr_of!(RAW) as *const c_void) };
    capture_stderr();
    write_seq(std::ptr::addr_of!(ENTER) as *const u8, ENTER_LEN.load(Ordering::SeqCst));
    IS_RAW.store(true, Ordering::SeqCst);
    CONTINUED.store(true, Ordering::SeqCst);
}

extern "C" fn on_signal(sig: c_int) {
    match sig {
        SIGWINCH => RESIZED.store(true, Ordering::SeqCst),
        SIGCONT => {
            if IS_RAW.load(Ordering::SeqCst) {
                // stopped by something else than SIGTSTP (SIGSTOP): the
                // shell may have reset the settings
                reenter();
            }
        }
        // SIGTSTP is blocked while its handler runs: stop with SIGSTOP,
        // which cannot be
        SIGTSTP => suspend_with(SIGSTOP),
        _ => {
            emergency_restore();
            unsafe {
                signal(sig, SIG_DFL);
                raise(sig);
            }
        }
    }
}

extern "C" fn on_exit() {
    emergency_restore();
}

fn install(on: bool) {
    let h = if on { on_signal as extern "C" fn(c_int) as usize } else { SIG_DFL };
    for sig in [SIGHUP, SIGINT, SIGQUIT, SIGTERM, SIGTSTP, SIGCONT, SIGWINCH] {
        unsafe { signal(sig, h) };
    }
}

fn suspend_with(sig: c_int) {
    let was_raw = IS_RAW.load(Ordering::SeqCst);
    emergency_restore();
    unsafe {
        signal(SIGTSTP, SIG_DFL);
        raise(sig);
        // continued here
        signal(SIGTSTP, on_signal as extern "C" fn(c_int) as usize);
    }
    if was_raw {
        reenter();
    }
}

/// Enter raw mode on stdin, install the signal handlers and the exit
/// handler. Returns 1, or 0 when stdin or stdout is not a terminal
/// (`patty_last_error` says which).
#[no_mangle]
pub extern "C" fn patty_open() -> i64 {
    unsafe {
        if isatty(0) == 0 || isatty(1) == 0 {
            set_error("stdin and stdout must be a terminal");
            return 0;
        }
        if tcgetattr(0, std::ptr::addr_of_mut!(SAVED) as *mut c_void) != 0 {
            set_error(format!("tcgetattr: {}", std::io::Error::last_os_error()));
            return 0;
        }
        std::ptr::copy_nonoverlapping(std::ptr::addr_of!(SAVED), std::ptr::addr_of_mut!(RAW), 1);
        cfmakeraw(std::ptr::addr_of_mut!(RAW) as *mut c_void);
        // TCSANOW: keys typed ahead are kept for the first frame
        if tcsetattr(0, TCSANOW, std::ptr::addr_of!(RAW) as *const c_void) != 0 {
            set_error(format!("tcsetattr: {}", std::io::Error::last_os_error()));
            return 0;
        }
        IS_RAW.store(true, Ordering::SeqCst);
        capture_stderr();
        install(true);
        if !AT_EXIT.swap(true, Ordering::SeqCst) {
            atexit(on_exit);
        }
    }
    1
}

/// Leave raw mode (the saved settings) and remove the signal handlers.
/// The pat side has written its restore sequence first.
#[no_mangle]
pub extern "C" fn patty_close() {
    if IS_RAW.swap(false, Ordering::SeqCst) {
        // TCSAFLUSH: input left unread (a late answer to a query) is
        // dropped, not handed to the shell
        unsafe { tcsetattr(0, TCSAFLUSH, std::ptr::addr_of!(SAVED) as *const c_void) };
        release_stderr();
    }
    install(false);
}

/// The sequences that enter the program's terminal modes and restore
/// them, for the signal and exit handlers (each cut at 1024 bytes).
#[no_mangle]
pub extern "C" fn patty_set_sequences(enter: *const c_char, restore: *const c_char) {
    let e = text(enter);
    let r = text(restore);
    let ne = e.len().min(SEQ_CAP);
    let nr = r.len().min(SEQ_CAP);
    ENTER_LEN.store(0, Ordering::SeqCst);
    RESTORE_LEN.store(0, Ordering::SeqCst);
    unsafe {
        std::ptr::copy_nonoverlapping(e.as_ptr(), std::ptr::addr_of_mut!(ENTER) as *mut u8, ne);
        std::ptr::copy_nonoverlapping(r.as_ptr(), std::ptr::addr_of_mut!(RESTORE) as *mut u8, nr);
    }
    ENTER_LEN.store(ne, Ordering::SeqCst);
    RESTORE_LEN.store(nr, Ordering::SeqCst);
}

/// The window's size: columns * 65536 + rows (0 when unknown).
#[no_mangle]
pub extern "C" fn patty_size() -> i64 {
    let mut ws: [u16; 4] = [0; 4];
    for fd in [1, 0, 2] {
        let r = unsafe { ioctl(fd, TIOCGWINSZ, ws.as_mut_ptr()) };
        if r == 0 && ws[0] > 0 && ws[1] > 0 {
            return (ws[1] as i64) * 65536 + ws[0] as i64;
        }
    }
    0
}

/// Read stdin into `buf` (at most `cap` bytes), waiting up to
/// `timeout_ms` (-1: no limit). Returns the bytes read, 0 when nothing
/// came (the timeout, or a signal: see `patty_flags`), -1 at the end of
/// input.
#[no_mangle]
pub extern "C" fn patty_read(buf: *mut u8, cap: i64, timeout_ms: i64) -> i64 {
    let wake = WAKE_READ.load(Ordering::SeqCst);
    let mut ps = [
        PollFd { fd: 0, events: POLLIN, revents: 0 },
        PollFd { fd: wake, events: POLLIN, revents: 0 },
    ];
    let n = if wake >= 0 { 2 } else { 1 };
    let r = unsafe { poll(ps.as_mut_ptr(), n, timeout_ms.clamp(-1, i32::MAX as i64) as c_int) };
    if r <= 0 {
        return 0;
    }
    if wake >= 0 && ps[1].revents != 0 {
        // woken: drain the pipe; stdin is read when it has bytes too
        let mut junk = [0u8; 256];
        while unsafe { read(wake, junk.as_mut_ptr() as *mut c_void, junk.len()) } > 0 {}
        if ps[0].revents == 0 {
            return 0;
        }
    }
    let p = &ps[0];
    if p.revents & POLLIN == 0 {
        return -1;
    }
    let n = unsafe { read(0, buf as *mut c_void, cap.max(0) as usize) };
    if n < 0 {
        let e = std::io::Error::last_os_error().raw_os_error().unwrap_or(0);
        return if e == 4 || e == 35 || e == 11 { 0 } else { -1 };
    }
    if n == 0 {
        return -1;
    }
    n as i64
}

// The wake pipe: a byte written to its write end (by another thread, or
// another library: a terminal emulator's reader, a file watcher) ends
// the wait of `patty_read`.
static WAKE_READ: AtomicI32 = AtomicI32::new(-1);
static WAKE_WRITE: AtomicI32 = AtomicI32::new(-1);
const F_SETFD: c_int = 2;
const FD_CLOEXEC: c_int = 1;

/// The wake pipe's write end, made on the first call (non-blocking,
/// closed on exec). Returns -1 when the pipe cannot be made.
#[no_mangle]
pub extern "C" fn patty_wake_fd() -> i64 {
    let w = WAKE_WRITE.load(Ordering::SeqCst);
    if w >= 0 {
        return w as i64;
    }
    let mut fds: [c_int; 2] = [-1, -1];
    unsafe {
        if pipe(fds.as_mut_ptr()) != 0 {
            return -1;
        }
        for fd in fds {
            fcntl(fd, F_SETFL, O_NONBLOCK);
            fcntl(fd, F_SETFD, FD_CLOEXEC);
        }
    }
    WAKE_READ.store(fds[0], Ordering::SeqCst);
    WAKE_WRITE.store(fds[1], Ordering::SeqCst);
    fds[1] as i64
}

/// Write a string to stdout, whole. Returns 1, 0 on an error.
#[no_mangle]
pub extern "C" fn patty_write(s: *const c_char) -> i64 {
    if s.is_null() {
        return 1;
    }
    let b = unsafe { CStr::from_ptr(s) }.to_bytes();
    write_all(b) as i64
}

/// What happened since the last call: 1 the window was resized, 2 the
/// program was continued after a stop (the screen must be drawn again).
#[no_mangle]
pub extern "C" fn patty_flags() -> i64 {
    let mut f = 0;
    if RESIZED.swap(false, Ordering::SeqCst) {
        f |= 1;
    }
    if CONTINUED.swap(false, Ordering::SeqCst) {
        f |= 2;
    }
    f
}

/// Stop the program as Ctrl-Z does in a shell: the terminal restored,
/// then raw mode and the program's modes entered again when continued.
#[no_mangle]
pub extern "C" fn patty_suspend() {
    suspend_with(SIGTSTP);
}

/// An environment variable, "" when unset.
#[no_mangle]
pub extern "C" fn patty_env(name: *const c_char) -> *const c_char {
    let n = String::from_utf8_lossy(&text(name)).into_owned();
    let v = std::env::var(n).unwrap_or_default();
    ENV_OUT.with(|o| {
        *o.borrow_mut() = CString::new(v.replace('\0', "")).unwrap_or_default();
        o.borrow().as_ptr()
    })
}

/// Why the last call failed.
#[no_mangle]
pub extern "C" fn patty_last_error() -> *const c_char {
    LAST_ERROR.with(|e| e.borrow().as_ptr())
}
