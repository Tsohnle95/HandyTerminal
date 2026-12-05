//! PTY + terminal grid, one session per tab.
//!
//! Sessions are independent (own PTY, grid, reader thread); a single active
//! index decides what the view renders and types into.

use std::ffi::c_void;
use std::io::{Read, Write};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Instant;

use alacritty_terminal::event::{Event, EventListener, WindowSize};
use alacritty_terminal::grid::Dimensions;
use alacritty_terminal::index::{Column, Line, Point};
use alacritty_terminal::term::cell::Flags;
use alacritty_terminal::term::{Config as TermConfig, Term};
use alacritty_terminal::vte::ansi::{Color, NamedColor, Processor, Rgb};
use portable_pty::{native_pty_system, CommandBuilder, MasterPty, PtySize};

const DEFAULT_FG: (u8, u8, u8) = (0xc7, 0xc7, 0xc7);
const DEFAULT_BG: (u8, u8, u8) = (0x0a, 0x0c, 0x0f);

/// Byte-level trace, enabled by `HT_TRACE=<path>`.
///
/// The idle-based `[pty] output` line only shows reads that follow a pause, so
/// it cannot tell "the shell printed nothing" from "the app read it but never
/// painted it". With a trace every byte written to the PTY (`in`), every byte
/// read from it (`out`), and the resulting screen (`grid`) are recorded in
/// order, which is what actually answers that question.
static TRACE: OnceLock<Mutex<Option<std::fs::File>>> = OnceLock::new();
static TRACE_START: OnceLock<Instant> = OnceLock::new();

fn trace_enabled() -> bool {
    TRACE
        .get_or_init(|| {
            let Ok(path) = std::env::var("HT_TRACE") else {
                return Mutex::new(None);
            };
            let file = std::fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(&path)
                .map_err(|err| eprintln!("[trace] cannot open {path}: {err}"))
                .ok();
            if file.is_some() {
                eprintln!("[trace] writing {path}");
            }
            Mutex::new(file)
        })
        .lock()
        .map(|file| file.is_some())
        .unwrap_or(false)
}

/// Printable rendering of a byte stream: escapes stay visible and long reads
/// are cut, so one line per read is enough to identify what arrived.
fn escape_bytes(bytes: &[u8], limit: usize) -> String {
    let mut out = String::new();
    for &byte in bytes.iter().take(limit) {
        match byte {
            b'\n' => out.push_str("\\n"),
            b'\r' => out.push_str("\\r"),
            b'\t' => out.push_str("\\t"),
            0x1b => out.push_str("\\e"),
            0x20..=0x7e => out.push(byte as char),
            _ => out.push_str(&format!("\\x{byte:02x}")),
        }
    }
    if bytes.len() > limit {
        out.push_str("…");
    }
    out
}

fn trace_line(kind: &str, size: usize, body: &str) {
    if !trace_enabled() {
        return;
    }
    let start = TRACE_START.get_or_init(Instant::now);
    let stamp = start.elapsed().as_secs_f64();
    if let Some(mutex) = TRACE.get() {
        if let Ok(mut guard) = mutex.lock() {
            if let Some(file) = guard.as_mut() {
                let _ = writeln!(file, "[trace] {kind} {stamp:9.3}s {size:5}b {body}");
                let _ = file.flush();
            }
        }
    }
}

/// Log a draw with its own timestamp: the gap between a PTY read and the next
/// paint is the only honest measure of "the screen felt dead".
pub fn trace_draw() {
    if trace_enabled() {
        trace_line("draw", 0, "");
    }
}

/// Log one key event as the view received it: key code, characters, modifiers
/// and what (if anything) it produced. A key that arrives and produces nothing
/// is the difference between "the shell ignored Return" and "the app ate it".
pub fn trace_key(
    key_code: u16,
    characters: Option<&str>,
    ignoring: Option<&str>,
    modifiers: usize,
    marked: bool,
    search: bool,
    produced: Option<usize>,
) {
    if !trace_enabled() {
        return;
    }
    let produced = match produced {
        Some(size) => format!("->{size}b"),
        None => "->none".to_string(),
    };
    trace_line(
        "key",
        key_code as usize,
        &format!(
            "code={key_code} chars={:?} ignoring={:?} mods=0x{modifiers:x} marked={marked} search={search} {produced}",
            characters.unwrap_or(""),
            ignoring.unwrap_or(""),
        ),
    );
}

fn trace_bytes(kind: &str, bytes: &[u8]) {
    if trace_enabled() {
        trace_line(
            kind,
            bytes.len(),
            &format!("\"{}\"", escape_bytes(bytes, 160)),
        );
    }
}

/// The visible screen as text, one string per row. Used by the trace and by the
/// unit tests that prove output reaches the grid.
fn render_rows(term: &Term<Proxy>, rows: usize) -> Vec<String> {
    let offset = term.renderable_content().display_offset;
    let mut lines: Vec<String> = Vec::new();
    for indexed in term.renderable_content().display_iter {
        let line = indexed.point.line.0;
        if line < 0 {
            continue;
        }
        let row = line as usize + offset;
        if row >= rows {
            continue;
        }
        let col = indexed.point.column.0;
        while lines.len() <= row {
            lines.push(String::new());
        }
        let text = &mut lines[row];
        while text.chars().count() <= col {
            text.push(' ');
        }
        text.push(indexed.cell.c);
    }
    lines
}

/// Dump the active screen to the trace when it changed. Called from the 1 Hz
/// refresh while the panel is up, so a frozen screen still leaves a record of
/// what the grid actually holds.
pub fn trace_screen() {
    if !trace_enabled() {
        return;
    }
    let Some(session) = active_session() else {
        return;
    };
    let (cols, rows) = session.size.lock().map(|size| *size).unwrap_or((80, 24));
    let Ok(terminal) = session.terminal.lock() else {
        return;
    };
    let lines = render_rows(&terminal.term, rows as usize);
    drop(terminal);
    trace_line("grid", lines.len(), &format!("{cols}x{rows}"));
    for (index, line) in lines.iter().enumerate() {
        trace_line("grid", index, &format!("|{line}"));
    }
}

struct Terminal {
    term: Term<Proxy>,
    parser: Processor,
}

/// Variables that describe *how HandyTerminal itself was started*, not the
/// user's session. A shell that inherits them behaves differently from
/// Terminal.app: `TERM=dumb`, `ELECTRON_RUN_AS_NODE=1`, `NO_COLOR`, `PAGER=cat`
/// and a dev tool's `DSH_*` markers can all change what a command prints, which
/// is indistinguishable from a broken terminal. Identity, locale, PATH and
/// TMPDIR are passed through, because that is what a terminal hands its shell.
const LAUNCH_CONTEXT_VARS: [&str; 8] = [
    "ELECTRON_RUN_AS_NODE",
    "COMMAND_MODE",
    "NO_COLOR",
    "PAGER",
    "GIT_PAGER",
    "_",
    "MallocNanoZone",
    // A terminal tells the shell which terminal it is through TERM_PROGRAM;
    // leaving another app's bundle id behind misleads tools that read it.
    "__CFBundleIdentifier",
];

fn sanitize_environment(cmd: &mut CommandBuilder) {
    for key in LAUNCH_CONTEXT_VARS {
        cmd.env_remove(key);
    }
    // Namespaced markers from whatever launched the app (a DSH shell exports
    // DSH_SHELL=1, a CI runner exports its own) must not look like the user's
    // settings inside the terminal.
    let names: Vec<String> = std::env::vars().map(|(key, _)| key).collect();
    for key in names {
        if key.starts_with("DSH_") {
            cmd.env_remove(&key);
        }
    }
}

/// Answers the terminal queries that `alacritty_terminal` produces (device
/// attributes, cursor position, size and color reports). Dropping these leaves
/// programs waiting forever for a response a real terminal always sends.
struct Proxy {
    writer: Arc<Mutex<Box<dyn Write + Send>>>,
    size: Arc<Mutex<(u16, u16)>>,
}

impl Proxy {
    fn respond(&self, text: &str) {
        if text.is_empty() {
            return;
        }
        if let Ok(mut writer) = self.writer.lock() {
            let _ = writer.write_all(text.as_bytes());
            let _ = writer.flush();
        }
    }
}

impl EventListener for Proxy {
    fn send_event(&self, event: Event) {
        match event {
            Event::PtyWrite(text) => self.respond(&text),
            Event::TextAreaSizeRequest(formatter) => {
                let (cols, rows) = *self
                    .size
                    .lock()
                    .unwrap_or_else(|poison| poison.into_inner());
                self.respond(&formatter(WindowSize {
                    num_lines: rows,
                    num_cols: cols,
                    cell_width: 0,
                    cell_height: 0,
                }));
            }
            Event::ColorRequest(index, formatter) => {
                let (r, g, b) = color_for_index(index);
                self.respond(&formatter(Rgb { r, g, b }));
            }
            _ => {}
        }
    }
}

fn color_for_index(index: usize) -> (u8, u8, u8) {
    match index {
        256 => DEFAULT_FG,
        257 => DEFAULT_BG,
        258 => DEFAULT_FG,
        _ => palette(index as u8),
    }
}

struct Dims {
    cols: usize,
    rows: usize,
}

impl Dimensions for Dims {
    fn columns(&self) -> usize {
        self.cols
    }
    fn screen_lines(&self) -> usize {
        self.rows
    }
    fn total_lines(&self) -> usize {
        self.rows
    }
}

struct Session {
    pid: Option<u32>,
    cwd: Mutex<Option<(std::time::Instant, Option<String>)>>,
    terminal: Mutex<Terminal>,
    master: Mutex<Box<dyn MasterPty + Send>>,
    writer: Arc<Mutex<Box<dyn Write + Send>>>,
    size: Arc<Mutex<(u16, u16)>>,
}

static SESSIONS: OnceLock<Mutex<Vec<Arc<Session>>>> = OnceLock::new();
static ACTIVE: AtomicUsize = AtomicUsize::new(0);
static COMMAND: OnceLock<String> = OnceLock::new();

fn sessions() -> &'static Mutex<Vec<Arc<Session>>> {
    SESSIONS.get_or_init(|| Mutex::new(Vec::new()))
}

/// Command to run before leaving an interactive shell (diagnostics/tests).
pub fn set_command(command: String) {
    let _ = COMMAND.set(command);
}

/// Start the first tab.
pub fn start(cols: u16, rows: u16) -> Result<(), String> {
    spawn_session(cols, rows, None, None)?;
    Ok(())
}

/// Open a new tab and make it active. Returns its index.
pub fn new_tab(cols: u16, rows: u16) -> Result<usize, String> {
    spawn_session(cols, rows, None, None)
}

/// Test hook: open a tab running `command`.
pub fn new_tab_cmd(cols: u16, rows: u16, command: &str) -> Result<usize, String> {
    spawn_session(cols, rows, Some(command), None)
}

fn spawn_session(
    cols: u16,
    rows: u16,
    command: Option<&str>,
    cwd: Option<&str>,
) -> Result<usize, String> {
    let pty_system = native_pty_system();
    let pair = pty_system
        .openpty(PtySize {
            rows,
            cols,
            pixel_width: 0,
            pixel_height: 0,
        })
        .map_err(|err| format!("openpty: {err}"))?;

    let shell = std::env::var("SHELL").unwrap_or_else(|_| "/bin/zsh".into());
    let home = std::env::var("HOME").unwrap_or_else(|_| "/".into());

    let mut cmd = CommandBuilder::new(&shell);
    let command = command
        .map(|value| value.to_string())
        .or_else(|| COMMAND.get().cloned())
        .or_else(|| std::env::var("HT_EXEC").ok())
        .filter(|command| !command.is_empty());
    match command {
        Some(command) => {
            // Interactive so the user's rc file (PATH, aliases) is loaded.
            cmd.arg("-l");
            cmd.arg("-i");
            cmd.arg("-c");
            cmd.arg(format!("{command}; exec {shell} -li"));
        }
        None => {
            // Login *and* interactive: `-l` alone skips ~/.zshrc, which is where
            // PATH additions (cargo, node, opencode, ...) usually live, leaving
            // the panel's shell without the user's build environment.
            cmd.arg("-l");
            cmd.arg("-i");
        }
    }
    cmd.cwd(cwd.unwrap_or(&home));
    // launchd starts the app with a minimal environment; make sure the shell's
    // own identity is present so login/rc logic behaves like a normal terminal.
    cmd.env("HOME", &home);
    cmd.env("SHELL", &shell);
    for (key, value) in [
        ("TERM", "xterm-256color"),
        ("COLORTERM", "truecolor"),
        ("TERM_PROGRAM", "HandyTerminal"),
        ("TERM_PROGRAM_VERSION", "0.1.0"),
    ] {
        cmd.env(key, value);
    }
    sanitize_environment(&mut cmd);
    // A terminal is a UTF-8 terminal. `LANG=C`/`C.UTF-8` are what a launcher
    // that never set a locale leaves behind; C.UTF-8 is also not a locale
    // macOS resolves, so text programs silently drop to ASCII.
    let lang = std::env::var("LANG").unwrap_or_default();
    if matches!(lang.as_str(), "" | "C" | "POSIX" | "C.UTF-8") {
        cmd.env("LANG", "en_US.UTF-8");
    }

    let child = pair
        .slave
        .spawn_command(cmd)
        .map_err(|err| format!("spawn shell: {err}"))?;
    let child_pid = child.process_id();
    drop(pair.slave);

    let mut reader = pair
        .master
        .try_clone_reader()
        .map_err(|err| format!("pty reader: {err}"))?;
    let writer = Arc::new(Mutex::new(
        pair.master
            .take_writer()
            .map_err(|err| format!("pty writer: {err}"))?,
    ));
    let size = Arc::new(Mutex::new((cols, rows)));

    let config = TermConfig {
        scrolling_history: crate::config::get().scrollback,
        ..TermConfig::default()
    };
    let term = Term::new(
        config,
        &Dims {
            cols: cols as usize,
            rows: rows as usize,
        },
        Proxy {
            writer: writer.clone(),
            size: size.clone(),
        },
    );

    let session = Arc::new(Session {
        pid: child_pid,
        cwd: Mutex::new(None),
        terminal: Mutex::new(Terminal {
            term,
            parser: Processor::new(),
        }),
        master: Mutex::new(pair.master),
        writer,
        size,
    });

    let index = {
        let mut list = sessions().lock().map_err(|_| "session lock poisoned")?;
        list.push(session.clone());
        list.len() - 1
    };
    ACTIVE.store(index, Ordering::Relaxed);

    std::thread::spawn(move || {
        let mut child = child;
        let _ = child.wait();
    });

    let reader_session = session.clone();
    std::thread::spawn(move || {
        let mut buffer = [0u8; 16 * 1024];
        let mut last_read = std::time::Instant::now();
        loop {
            match reader.read(&mut buffer) {
                Ok(0) => break,
                Ok(count) => {
                    trace_bytes("out", &buffer[..count]);
                    // After an idle gap, record that output arrived; this makes a
                    // "frozen screen" distinguishable from "the shell printed
                    // nothing" in the log.
                    if last_read.elapsed().as_secs_f32() > 1.0 {
                        let head: String = buffer[..count.min(24)]
                            .iter()
                            .map(|byte| match byte {
                                b'\n' => "\\n".to_string(),
                                b'\r' => "\\r".to_string(),
                                0x20..=0x7e => (*byte as char).to_string(),
                                _ => ".".to_string(),
                            })
                            .collect();
                        eprintln!(
                            "[pty] output after {:.1}s idle ({} bytes, head={:?})",
                            last_read.elapsed().as_secs_f32(),
                            count,
                            head
                        );
                    }
                    last_read = std::time::Instant::now();
                    if let Ok(mut terminal) = reader_session.terminal.lock() {
                        let Terminal { term, parser } = &mut *terminal;
                        parser.advance(term, &buffer[..count]);
                    }
                    request_redraw();
                }
                Err(_) => break,
            }
        }
        retire_session(&reader_session);
        request_redraw();
    });

    Ok(index)
}

fn request_redraw() {
    use dispatch2::DispatchQueue;
    DispatchQueue::main().exec_async(crate::view::request_redraw);
}

fn active_session() -> Option<Arc<Session>> {
    let index = ACTIVE.load(Ordering::Relaxed);
    sessions().lock().ok()?.get(index).cloned()
}

extern "C" {
    fn proc_pidinfo(pid: i32, flavor: i32, arg: u64, buffer: *mut c_void, size: i32) -> i32;
}

const PROC_PIDVNODEPATHINFO: i32 = 9;
const VNODEPATHINFO_SIZE: usize = 2352;
const CWD_PATH_OFFSET: usize = 152;
const MAXPATHLEN: usize = 1024;

fn cwd_for_pid(pid: u32) -> Option<String> {
    let mut buffer = [0u8; VNODEPATHINFO_SIZE];
    let written = unsafe {
        proc_pidinfo(
            pid as i32,
            PROC_PIDVNODEPATHINFO,
            0,
            buffer.as_mut_ptr() as *mut c_void,
            VNODEPATHINFO_SIZE as i32,
        )
    };
    if written <= 0 {
        return None;
    }
    let path = &buffer[CWD_PATH_OFFSET..CWD_PATH_OFFSET + MAXPATHLEN];
    let end = path.iter().position(|byte| *byte == 0)?;
    if end == 0 {
        return None;
    }
    String::from_utf8(path[..end].to_vec()).ok()
}

/// Current directory of a tab's shell, cached briefly (draw calls this).
pub fn tab_cwd(index: usize) -> Option<String> {
    let session = sessions().lock().ok()?.get(index).cloned()?;
    {
        if let Ok(cache) = session.cwd.lock() {
            if let Some((at, value)) = &*cache {
                if at.elapsed() < std::time::Duration::from_millis(300) {
                    return value.clone();
                }
            }
        }
    }
    let value = session.pid.and_then(cwd_for_pid);
    if let Ok(mut cache) = session.cwd.lock() {
        *cache = Some((std::time::Instant::now(), value.clone()));
    }
    value
}

/// The shell exited on its own: drop that tab (and hide an empty panel).
fn retire_session(session: &Arc<Session>) {
    let index = {
        let Ok(list) = sessions().lock() else { return };
        list.iter()
            .position(|candidate| Arc::ptr_eq(candidate, session))
    };
    let Some(index) = index else { return };
    close_tab(index);
    if tab_count() == 0 {
        use dispatch2::DispatchQueue;
        DispatchQueue::main().exec_async(crate::panel::request_hide);
    }
}

pub fn tab_count() -> usize {
    sessions().lock().map(|list| list.len()).unwrap_or(0)
}

pub fn active_index() -> usize {
    ACTIVE.load(Ordering::Relaxed)
}

extern "C" {
    fn proc_listchildpids(pid: i32, buffer: *mut std::ffi::c_void, size: i32) -> i32;
}

/// A shell with no children is idle (at a prompt); only those are restarted on
/// wake so running builds/servers are not killed.
fn shell_is_idle(pid: u32) -> bool {
    let mut buffer = [0u8; 64 * std::mem::size_of::<i32>()];
    let written = unsafe {
        proc_listchildpids(
            pid as i32,
            buffer.as_mut_ptr() as *mut _,
            buffer.len() as i32,
        )
    };
    written <= 0
}

/// Restart one tab's shell in place, keeping its working directory. This is the
/// escape hatch for a wedged shell (lost job control, stale options, ...).
pub fn restart_tab(index: usize) -> bool {
    let (cwd, cols, rows) = {
        let Ok(list) = sessions().lock() else {
            return false;
        };
        let Some(session) = list.get(index) else {
            return false;
        };
        let size = session
            .size
            .lock()
            .ok()
            .map(|size| *size)
            .unwrap_or((80, 24));
        (tab_cwd(index), size.0, size.1)
    };
    if !close_tab(index) {
        return false;
    }
    eprintln!("[term] restart tab {index} (cwd {:?})", cwd);
    if let Err(err) = spawn_session(cols, rows, None, cwd.as_deref()) {
        eprintln!("[term] shell restart failed: {err}");
        return false;
    }
    if let Ok(mut list) = sessions().lock() {
        if let Some(session) = list.pop() {
            let position = index.min(list.len());
            list.insert(position, session);
            ACTIVE.store(position, Ordering::Relaxed);
        }
    }
    request_redraw();
    true
}

/// After a system wake, replace idle shells. A long-lived zsh can lose its
/// ability to run external commands across a sleep/wake cycle; a fresh shell is
/// the only reliable cure, and idle shells have nothing to lose.
pub fn restart_idle_after_wake() {
    let count = tab_count();
    let mut restarted = 0;
    for index in 0..count {
        let pid = sessions()
            .lock()
            .ok()
            .and_then(|list| list.get(index).and_then(|session| session.pid));
        if pid.map(shell_is_idle).unwrap_or(false) && restart_tab(index) {
            restarted += 1;
        }
    }
    eprintln!("[term] wake: restarted {restarted}/{count} idle shells");
}

/// Close one tab: hang up its shell, drop it from the registry, and keep the
/// active index pointing at a live tab. Returns false when the index is gone.
pub fn close_tab(index: usize) -> bool {
    let removed = {
        let Ok(mut list) = sessions().lock() else {
            return false;
        };
        if index >= list.len() {
            return false;
        }
        let session = list.remove(index);
        if let Some(pid) = session.pid {
            // The shell is a session leader; signal its group so the TUI and
            // children die with it, then the process itself as a fallback.
            unsafe {
                libc::kill(-(pid as i32), libc::SIGHUP);
                libc::kill(pid as i32, libc::SIGHUP);
            }
        }
        list.len()
    };

    let current = ACTIVE.load(Ordering::Relaxed);
    let next = if removed == 0 {
        0
    } else if index < current {
        current - 1
    } else {
        current.min(removed - 1)
    };
    ACTIVE.store(next, Ordering::Relaxed);
    request_redraw();
    true
}

/// Select a tab by index; out-of-range requests are ignored.
pub fn select(index: usize) -> bool {
    let count = tab_count();
    if index >= count {
        return false;
    }
    ACTIVE.store(index, Ordering::Relaxed);
    request_redraw();
    true
}

/// Scroll the active tab's viewport (positive = back into history).
pub fn scroll(lines: i32) {
    if lines == 0 {
        return;
    }
    if let Some(session) = active_session() {
        if let Ok(mut terminal) = session.terminal.lock() {
            terminal
                .term
                .scroll_display(alacritty_terminal::grid::Scroll::Delta(lines));
        }
        request_redraw();
    }
}

/// Current scrollback offset (0 = live bottom), for diagnostics/tests.
pub fn display_offset() -> Option<usize> {
    active_session().and_then(|session| {
        session
            .terminal
            .lock()
            .ok()
            .map(|t| t.term.renderable_content().display_offset)
    })
}

/// Jump the active tab back to the live output.
pub fn scroll_to_bottom() {
    if let Some(session) = active_session() {
        if let Ok(mut terminal) = session.terminal.lock() {
            terminal
                .term
                .scroll_display(alacritty_terminal::grid::Scroll::Bottom);
        }
    }
}

pub fn write(bytes: &[u8]) {
    let Some(session) = active_session() else {
        return;
    };
    trace_bytes("in", bytes);
    if let Ok(mut writer) = session.writer.lock() {
        let _ = writer.write_all(bytes);
        let _ = writer.flush();
    };
}

pub fn resize(cols: u16, rows: u16) {
    let Some(session) = active_session() else {
        return;
    };
    let mut size = match session.size.lock() {
        Ok(size) => size,
        Err(_) => return,
    };
    if *size == (cols, rows) {
        return;
    }
    *size = (cols, rows);
    drop(size);

    if let Ok(master) = session.master.lock() {
        let _ = master.resize(PtySize {
            rows,
            cols,
            pixel_width: 0,
            pixel_height: 0,
        });
    }
    if let Ok(mut terminal) = session.terminal.lock() {
        terminal.term.resize(Dims {
            cols: cols as usize,
            rows: rows as usize,
        });
    }
    request_redraw();
}

/// Whether the active tab's application asked for mouse reporting.
pub fn mouse_reporting() -> bool {
    use alacritty_terminal::term::TermMode;
    active_session()
        .and_then(|session| {
            session
                .terminal
                .lock()
                .ok()
                .map(|t| t.term.mode().intersects(TermMode::MOUSE_MODE))
        })
        .unwrap_or(false)
}

pub fn sgr_mouse() -> bool {
    use alacritty_terminal::term::TermMode;
    active_session()
        .and_then(|session| {
            session
                .terminal
                .lock()
                .ok()
                .map(|t| t.term.mode().contains(TermMode::SGR_MOUSE))
        })
        .unwrap_or(false)
}

pub fn mouse_motion() -> bool {
    use alacritty_terminal::term::TermMode;
    active_session()
        .and_then(|session| {
            session
                .terminal
                .lock()
                .ok()
                .map(|t| t.term.mode().contains(TermMode::MOUSE_MOTION))
        })
        .unwrap_or(false)
}

/// Case-insensitive matches of `query` in the scrollback + screen, as
/// `(grid line, start column, end column exclusive)`.
pub fn search(query: &str) -> Vec<(i32, usize, usize)> {
    let Some(session) = active_session() else {
        return Vec::new();
    };
    let Ok(terminal) = session.terminal.lock() else {
        return Vec::new();
    };
    search_in(&terminal.term, query)
}

fn search_in(term: &Term<Proxy>, query: &str) -> Vec<(i32, usize, usize)> {
    if query.is_empty() {
        return Vec::new();
    }
    let columns = term.columns();
    let screen = term.screen_lines() as i32;
    let history = term.total_lines() as i32 - screen;
    let needle = query.to_lowercase();
    let mut matches = Vec::new();
    for line in -history..screen {
        let mut text = String::new();
        let mut columns_of: Vec<usize> = Vec::with_capacity(columns);
        for column in 0..columns {
            let cell = &term.grid()[Point::new(Line(line), Column(column))];
            if cell
                .flags
                .intersects(Flags::WIDE_CHAR_SPACER | Flags::LEADING_WIDE_CHAR_SPACER)
            {
                continue;
            }
            text.push(cell.c);
            columns_of.push(column);
        }
        let haystack = text.to_lowercase();
        let mut from = 0;
        while let Some(offset) = haystack[from..].find(&needle) {
            let at = from + offset;
            let last = at + needle.chars().count() - 1;
            if let (Some(&start), Some(&end)) = (columns_of.get(at), columns_of.get(last)) {
                matches.push((line, start, end + 1));
            }
            from = at + 1;
            if matches.len() >= 1000 {
                return matches;
            }
        }
    }
    matches
}

/// Grid line at the top of the viewport (negative for scrollback).
pub fn top_line() -> i32 {
    active_session()
        .and_then(|session| {
            session
                .terminal
                .lock()
                .ok()
                .map(|t| -(t.term.renderable_content().display_offset as i32))
        })
        .unwrap_or(0)
}

/// Scroll so `line` is at the top of the viewport.
pub fn scroll_to_line(line: i32) {
    if let Some(session) = active_session() {
        if let Ok(mut terminal) = session.terminal.lock() {
            let current = terminal.term.renderable_content().display_offset as i32;
            let target = (-line).max(0);
            let delta = target - current;
            if delta != 0 {
                terminal
                    .term
                    .scroll_display(alacritty_terminal::grid::Scroll::Delta(delta));
            }
        }
        request_redraw();
    }
}

/// Text in the viewport rectangle (top-left to bottom-right, 0-based rows).
pub fn selection_text(start: (usize, usize), end: (usize, usize)) -> String {
    let Some(session) = active_session() else {
        return String::new();
    };
    let Ok(terminal) = session.terminal.lock() else {
        return String::new();
    };
    let offset = terminal.term.renderable_content().display_offset as i32;
    let columns = terminal.term.columns();
    if columns == 0 {
        return String::new();
    }
    let mut out = String::new();
    for row in start.0..=end.0 {
        let line = row as i32 - offset;
        let (c0, c1) = if row == start.0 && row == end.0 {
            (start.1, end.1)
        } else if row == start.0 {
            (start.1, columns - 1)
        } else if row == end.0 {
            (0, end.1)
        } else {
            (0, columns - 1)
        };
        let mut line_text = String::new();
        for col in c0.min(columns - 1)..=c1.min(columns - 1) {
            let cell = &terminal.term.grid()[Point::new(Line(line), Column(col))];
            if cell
                .flags
                .intersects(Flags::WIDE_CHAR_SPACER | Flags::LEADING_WIDE_CHAR_SPACER)
            {
                continue;
            }
            line_text.push(cell.c);
            if let Some(zerowidth) = cell.zerowidth() {
                line_text.extend(zerowidth.iter());
            }
        }
        while line_text.ends_with(' ') {
            line_text.pop();
        }
        out.push_str(&line_text);
        out.push('\n');
    }
    out.pop();
    out
}

fn is_word_char(ch: char) -> bool {
    ch.is_alphanumeric() || "._-/:~@".contains(ch)
}

/// Word boundaries around a cell (double-click selection).
pub fn word_range(row: usize, col: usize) -> Option<((usize, usize), (usize, usize))> {
    let session = active_session()?;
    let terminal = session.terminal.lock().ok()?;
    let offset = terminal.term.renderable_content().display_offset as i32;
    let columns = terminal.term.columns();
    if columns == 0 {
        return None;
    }
    let line = row as i32 - offset;
    let ch_at = |column: usize| -> char {
        if column >= columns {
            ' '
        } else {
            terminal.term.grid()[Point::new(Line(line), Column(column))].c
        }
    };
    let mut start = col.min(columns - 1);
    if !is_word_char(ch_at(start)) {
        return Some(((row, start), (row, start)));
    }
    let mut end = start;
    while start > 0 && is_word_char(ch_at(start - 1)) {
        start -= 1;
    }
    while end + 1 < columns && is_word_char(ch_at(end + 1)) {
        end += 1;
    }
    Some(((row, start), (row, end)))
}

/// Whether the active tab has bracketed paste enabled (shells/TUIs set this).
pub fn bracketed_paste() -> bool {
    use alacritty_terminal::term::TermMode;
    active_session()
        .and_then(|session| {
            session
                .terminal
                .lock()
                .ok()
                .map(|t| t.term.mode().contains(TermMode::BRACKETED_PASTE))
        })
        .unwrap_or(false)
}

/// Test seam (`type=` in `test.conf`): write text through the same PTY path as
/// pasting it and pressing Return, so the whole shell → grid → screen chain can
/// be exercised without a human at the keyboard.
pub fn test_type(text: &str) {
    eprintln!("[test] typing {text:?}");
    if bracketed_paste() {
        write(format!("\x1b[200~{text}\x1b[201~").as_bytes());
    } else {
        write(text.as_bytes());
    }
    write(b"\r");
}

pub fn app_cursor_keys() -> bool {
    use alacritty_terminal::term::TermMode;
    active_session()
        .and_then(|session| {
            session
                .terminal
                .lock()
                .ok()
                .map(|t| t.term.mode().contains(TermMode::APP_CURSOR))
        })
        .unwrap_or(false)
}

pub struct Run {
    pub row: usize,
    pub col: usize,
    /// First column after this run (wide glyphs advance two columns).
    pub end_col: usize,
    pub text: String,
    pub fg: (u8, u8, u8),
    pub bold: bool,
    pub italic: bool,
    pub underline: bool,
    pub strikethrough: bool,
}

pub struct Snapshot {
    pub runs: Vec<Run>,
    pub backgrounds: Vec<(usize, usize, (u8, u8, u8))>,
    pub cursor: Option<(usize, usize)>,
}

impl Snapshot {
    fn empty() -> Self {
        Self {
            runs: Vec::new(),
            backgrounds: Vec::new(),
            cursor: None,
        }
    }
}

/// Copy the visible grid into plain data so drawing never holds the lock.
pub fn snapshot(rows: usize) -> Snapshot {
    let Some(session) = active_session() else {
        return Snapshot::empty();
    };
    let Ok(terminal) = session.terminal.lock() else {
        return Snapshot::empty();
    };
    snapshot_of(&terminal.term, rows)
}

/// The snapshot the view paints for one grid. Split out of [`snapshot`] so a
/// test can push a real session's bytes through the *same* mapping the screen
/// uses (viewport offset, wide-glyph runs, inverse, cursor) without an app.
fn snapshot_of(term: &Term<Proxy>, rows: usize) -> Snapshot {
    let content = term.renderable_content();
    // Rows are relative to the current scrollback offset; history lines are
    // negative, so shift by the offset before mapping to a viewport row.
    let offset = content.display_offset as i32;
    let mut snapshot = Snapshot::empty();
    let mut current: Option<Run> = None;

    for indexed in content.display_iter {
        let point = indexed.point;
        let cell = indexed.cell;
        let row = point.line.0 + offset;
        if row < 0 || row as usize >= rows {
            continue;
        }
        let row = row as usize;
        let col = point.column.0;

        if cell.flags.contains(Flags::WIDE_CHAR_SPACER) {
            continue;
        }

        let inverse = cell.flags.contains(Flags::INVERSE);
        let mut fg = resolve(cell.fg, DEFAULT_FG);
        let mut bg = resolve(cell.bg, DEFAULT_BG);
        if inverse {
            std::mem::swap(&mut fg, &mut bg);
        }
        if cell.flags.contains(Flags::DIM) {
            fg = dim(fg);
        }
        if bg != DEFAULT_BG {
            snapshot.backgrounds.push((row, col, bg));
        }

        let ch = cell.c;
        if ch <= ' ' || cell.flags.contains(Flags::HIDDEN) {
            if let Some(run) = current.take() {
                snapshot.runs.push(run);
            }
            continue;
        }

        let bold = cell.flags.contains(Flags::BOLD);
        let italic = cell.flags.contains(Flags::ITALIC);
        let underline = cell.flags.intersects(
            Flags::UNDERLINE
                | Flags::DOUBLE_UNDERLINE
                | Flags::UNDERCURL
                | Flags::DOTTED_UNDERLINE
                | Flags::DASHED_UNDERLINE,
        );
        let strikethrough = cell.flags.contains(Flags::STRIKEOUT);
        let wide = cell.flags.contains(Flags::WIDE_CHAR);
        let end_col = col + if wide { 2 } else { 1 };
        let zerowidth = cell.zerowidth().unwrap_or(&[]);
        match current.as_mut() {
            Some(run)
                if run.row == row
                    && run.end_col == col
                    && run.fg == fg
                    && run.bold == bold
                    && run.italic == italic
                    && run.underline == underline
                    && run.strikethrough == strikethrough =>
            {
                run.text.push(ch);
                run.text.extend(zerowidth.iter());
                run.end_col = end_col;
            }
            _ => {
                if let Some(run) = current.take() {
                    snapshot.runs.push(run);
                }
                let mut text = String::new();
                text.push(ch);
                text.extend(zerowidth.iter());
                current = Some(Run {
                    row,
                    col,
                    end_col,
                    text,
                    fg,
                    bold,
                    italic,
                    underline,
                    strikethrough,
                });
            }
        }
    }
    if let Some(run) = current {
        snapshot.runs.push(run);
    }

    // The cursor only belongs on screen at the live bottom.
    let cursor_row = content.cursor.point.line.0 + offset;
    if cursor_row >= 0 && (cursor_row as usize) < rows {
        snapshot.cursor = Some((cursor_row as usize, content.cursor.point.column.0));
    }
    snapshot
}

fn resolve(color: Color, default: (u8, u8, u8)) -> (u8, u8, u8) {
    match color {
        Color::Spec(rgb) => (rgb.r, rgb.g, rgb.b),
        Color::Indexed(index) => palette(index),
        Color::Named(named) => named_color(named, default),
    }
}

fn named_color(named: NamedColor, default: (u8, u8, u8)) -> (u8, u8, u8) {
    let index = named as u16;
    if index < 16 {
        return palette(index as u8);
    }
    match index {
        256 => DEFAULT_FG, // Foreground
        257 => DEFAULT_BG, // Background
        258 => DEFAULT_FG, // Cursor
        259..=261 => palette((index - 259 + 8) as u8),
        262..=264 => dim(palette((index - 262) as u8)),
        _ => default,
    }
}

fn palette(index: u8) -> (u8, u8, u8) {
    // Apple Terminal's default ANSI palette: muted enough to read comfortably
    // on the translucent dark panel (ours previously used brighter VSCode-ish
    // values, which made red output look bold).
    const BASE: [(u8, u8, u8); 16] = [
        (0x00, 0x00, 0x00),
        (0xc9, 0x1b, 0x00),
        (0x00, 0xc2, 0x00),
        (0xc7, 0xc4, 0x00),
        (0x02, 0x25, 0xc7),
        (0xca, 0x30, 0xc7),
        (0x00, 0xc5, 0xc7),
        (0xc7, 0xc7, 0xc7),
        (0x68, 0x68, 0x68),
        (0xff, 0x6e, 0x67),
        (0x5f, 0xfa, 0x68),
        (0xff, 0xfc, 0x67),
        (0x68, 0x71, 0xff),
        (0xff, 0x77, 0xff),
        (0x60, 0xfd, 0xff),
        (0xff, 0xff, 0xff),
    ];
    if index < 16 {
        return BASE[index as usize];
    }
    if index < 232 {
        let index = index - 16;
        let steps = [0u8, 95, 135, 175, 215, 255];
        let r = steps[(index / 36) as usize];
        let g = steps[((index % 36) / 6) as usize];
        let b = steps[(index % 6) as usize];
        return (r, g, b);
    }
    let value = 8 + (index - 232) * 10;
    (value, value, value)
}

fn dim(color: (u8, u8, u8)) -> (u8, u8, u8) {
    (
        (color.0 as u16 * 2 / 3) as u8,
        (color.1 as u16 * 2 / 3) as u8,
        (color.2 as u16 * 2 / 3) as u8,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn term_with(text: &str) -> Term<Proxy> {
        let writer = Arc::new(Mutex::new(
            Box::new(std::io::sink()) as Box<dyn Write + Send>
        ));
        let size = Arc::new(Mutex::new((80, 24)));
        let config = TermConfig {
            scrolling_history: 100,
            ..TermConfig::default()
        };
        let mut term = Term::new(config, &Dims { cols: 80, rows: 24 }, Proxy { writer, size });
        let mut parser: Processor = Processor::new();
        parser.advance(&mut term, text.as_bytes());
        term
    }

    #[test]
    fn search_is_case_insensitive() {
        let term = term_with("hello world\r\nsecond line\r\n");
        let matches = search_in(&term, "WORLD");
        assert!(
            matches
                .iter()
                .any(|&(line, start, end)| line == 0 && start == 6 && end == 11),
            "expected (0,6,11), got {matches:?}"
        );
    }

    #[test]
    fn search_reports_all_occurrences() {
        let term = term_with("ab ab ab\r\n");
        let matches = search_in(&term, "ab");
        assert!(matches.len() >= 3, "got {matches:?}");
    }

    #[test]
    fn empty_query_matches_nothing() {
        let term = term_with("anything\r\n");
        assert!(search_in(&term, "").is_empty());
    }

    fn replay(term: Term<Proxy>) -> Vec<String> {
        let bytes = std::fs::read(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/tests/fixtures/vela-session.bin"
        ))
        .expect("vela session fixture");
        let mut term = term;
        let mut parser: Processor = Processor::new();
        parser.advance(&mut term, &bytes);
        // The view paints `snapshot(rows)`, so assert on exactly that.
        let snapshot = snapshot_of(&term, 20);
        rows_from_snapshot(&snapshot)
    }

    fn rows_from_snapshot(snapshot: &Snapshot) -> Vec<String> {
        let mut rows: Vec<String> = vec![String::new(); 20];
        for run in &snapshot.runs {
            let row = &mut rows[run.row];
            while row.chars().count() < run.col {
                row.push(' ');
            }
            row.push_str(&run.text);
        }
        rows
    }

    fn fixture_term() -> Term<Proxy> {
        let writer = Arc::new(Mutex::new(
            Box::new(std::io::sink()) as Box<dyn Write + Send>
        ));
        let size = Arc::new(Mutex::new((63_u16, 20_u16)));
        Term::new(
            TermConfig {
                scrolling_history: 100,
                ..TermConfig::default()
            },
            &Dims { cols: 63, rows: 20 },
            Proxy { writer, size },
        )
    }

    /// A real pasted command, its Return, and the shell's answer, captured from
    /// zsh 63 columns wide — the panel's own shape. The screen the user sees must
    /// contain the command's output; if it does not, the terminal looks broken
    /// while the shell is fine.
    #[test]
    fn command_output_reaches_the_screen() {
        let rows = replay(fixture_term());
        let screen = rows.join("\n");
        for expected in [
            "Building Vela…",
            "   Compiling vela-ui v0.1.0 (crates/vela-ui)",
            "    Finished dev profile in 2.58s",
        ] {
            assert!(
                screen.contains(expected),
                "painted grid is missing {expected:?}:\n{screen}"
            );
        }
        assert_eq!(
            screen.matches("Finished dev profile").count(),
            1,
            "output must be painted once:\n{screen}"
        );
    }

    /// zsh repaints the accepted line (clearing the bracketed-paste highlight)
    /// and leaves the cursor at a fresh prompt. If that repaint does not land,
    /// the pasted text stays dark-on-light and the shell looks stuck.
    #[test]
    fn accepted_paste_is_repainted_and_cursor_follows() {
        let mut term = fixture_term();
        let bytes = std::fs::read(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/tests/fixtures/vela-session.bin"
        ))
        .expect("vela session fixture");
        let mut parser: Processor = Processor::new();
        parser.advance(&mut term, &bytes);
        let snapshot = snapshot_of(&term, 20);
        let inverse_visible = snapshot
            .backgrounds
            .iter()
            .any(|(_, _, rgb)| *rgb == (0xc7, 0xc7, 0xc7));
        assert!(
            !inverse_visible,
            "the pasted line is still drawn in inverse video: the accept repaint was lost"
        );
        let (row, col) = snapshot.cursor.expect("cursor must be on screen");
        assert!(row > 0, "cursor should sit below the submitted command");
        assert_eq!(col, 29, "cursor belongs right after the prompt");
    }
}
