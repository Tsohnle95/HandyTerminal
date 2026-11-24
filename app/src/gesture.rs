//! Backtick gesture: hold ` (shift allowed, so ~ works too) and scroll to
//! show/hide; a bare tap still types the character.
//!
//! Semantics copied from the Lua module: any scroll while held marks the key as
//! used, negative accumulated delta means "down" (show), momentum ticks are
//! swallowed, and the replay preserves Shift so ~ still types ~.

use std::cell::RefCell;
use std::ffi::c_void;
use std::sync::atomic::{AtomicBool, Ordering};

type CGEventRef = *mut c_void;
type CGEventTapProxy = *mut c_void;
type CFMachPortRef = *mut c_void;
type CFRunLoopSourceRef = *mut c_void;
type CFRunLoopRef = *mut c_void;
type CFStringRef = *mut c_void;

#[repr(C)]
struct CGPoint {
    x: f64,
    y: f64,
}

type CGEventTapCallBack =
    unsafe extern "C" fn(CGEventTapProxy, u32, CGEventRef, *mut c_void) -> CGEventRef;

const KEY_GRAVE: u16 = 50;
const EVENT_KEY_DOWN: u32 = 10;
const EVENT_KEY_UP: u32 = 11;
const EVENT_SCROLL_WHEEL: u32 = 22;
const TAP_DISABLED_BY_TIMEOUT: u32 = 0xFFFF_FFFE;
const TAP_DISABLED_BY_USER_INPUT: u32 = 0xFFFF_FFFF;

const FIELD_KEYCODE: u32 = 9;
const FIELD_AUTOREPEAT: u32 = 8;
const FIELD_DELTA_AXIS1: u32 = 11;
const FIELD_POINT_DELTA_AXIS1: u32 = 96;
const FIELD_SCROLL_PHASE: u32 = 99;
const FIELD_MOMENTUM_PHASE: u32 = 123;
const FIELD_SOURCE_USER_DATA: u32 = 42;

const FLAG_SHIFT: u64 = 1 << 17;
const FLAG_CONTROL: u64 = 1 << 18;
const FLAG_ALTERNATE: u64 = 1 << 19;
const FLAG_COMMAND: u64 = 1 << 20;
const FLAG_FN: u64 = 1 << 23;

const SYNTHETIC_TAG: i64 = 0x4854_4D31;
/// Pixels of accumulated scroll before the direction is considered deliberate.
/// Small enough to feel immediate, large enough that trackpad jitter or inertia
/// cannot flip the panel by accident.
const SCROLL_THRESHOLD: f64 = 24.0;

#[link(name = "CoreGraphics", kind = "framework")]
extern "C" {
    fn CGEventTapCreate(
        tap: u32,
        place: u32,
        options: u32,
        events_of_interest: u64,
        callback: Option<CGEventTapCallBack>,
        user_info: *mut c_void,
    ) -> CFMachPortRef;
    fn CGEventTapEnable(tap: CFMachPortRef, enable: bool);
    fn CGEventGetIntegerValueField(event: CGEventRef, field: u32) -> i64;
    fn CGEventGetFlags(event: CGEventRef) -> u64;
    fn CGEventGetLocation(event: CGEventRef) -> CGPoint;
    fn CGEventCreateKeyboardEvent(source: *mut c_void, key: u16, key_down: bool) -> CGEventRef;
    fn CGEventCreateScrollWheelEvent2(
        source: *mut c_void,
        units: u32,
        wheel_count: u32,
        wheel1: i32,
        wheel2: i32,
        wheel3: i32,
    ) -> CGEventRef;
    fn CGEventSetIntegerValueField(event: CGEventRef, field: u32, value: i64);
    fn CGEventPost(tap: u32, event: CGEventRef);
    fn CGEventSetFlags(event: CGEventRef, flags: u64);
    fn CGEventSourceKeyState(state: i32, key: u16) -> bool;
    fn CGPreflightListenEventAccess() -> bool;
    fn CGRequestListenEventAccess() -> bool;
    fn CGPreflightPostEventAccess() -> bool;
    fn CGRequestPostEventAccess() -> bool;
}

#[link(name = "CoreFoundation", kind = "framework")]
extern "C" {
    fn CFMachPortCreateRunLoopSource(
        allocator: *const c_void,
        port: CFMachPortRef,
        order: isize,
    ) -> CFRunLoopSourceRef;
    fn CFRunLoopAddSource(run_loop: CFRunLoopRef, source: CFRunLoopSourceRef, mode: CFStringRef);
    fn CFRunLoopGetMain() -> CFRunLoopRef;
    static kCFRunLoopCommonModes: CFStringRef;
}

#[link(name = "Carbon", kind = "framework")]
extern "C" {
    fn IsSecureEventInputEnabled() -> bool;
}

static INSTALLED: AtomicBool = AtomicBool::new(false);
static REQUESTED: AtomicBool = AtomicBool::new(false);

#[derive(Default)]
struct GestureState {
    held: bool,
    used: bool,
    /// Last direction that produced a command this hold: -1 show, 1 hide.
    /// A new command needs the opposite direction, so the panel can be opened
    /// and closed within one hold without releasing the key.
    last_dir: i32,
    accumulated: f64,
    sign: i32,
    shift: bool,
    scroll_px: f64,
}

thread_local! {
    static STATE: RefCell<GestureState> = RefCell::new(GestureState::default());
    static TAP: RefCell<CFMachPortRef> = const { RefCell::new(std::ptr::null_mut()) };
}

/// Returns false when the tap could not be created (usually no permission).
pub fn install() -> bool {
    unsafe {
        if INSTALLED.load(Ordering::Relaxed) {
            return true;
        }
        if !REQUESTED.swap(true, Ordering::Relaxed) {
            if !CGPreflightPostEventAccess() {
                CGRequestPostEventAccess();
            }
            if !CGPreflightListenEventAccess() {
                CGRequestListenEventAccess();
            }
        }

        let mask = (1u64 << EVENT_KEY_DOWN) | (1u64 << EVENT_KEY_UP) | (1u64 << EVENT_SCROLL_WHEEL);
        // kCGSessionEventTap = 1, kCGHeadInsertEventTap = 0, active tap = 0.
        let tap = CGEventTapCreate(1, 0, 0, mask, Some(callback), std::ptr::null_mut());
        if tap.is_null() {
            return false;
        }
        let source = CFMachPortCreateRunLoopSource(std::ptr::null(), tap, 0);
        if !source.is_null() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
        }
        CGEventTapEnable(tap, true);
        TAP.with(|slot| *slot.borrow_mut() = tap);
        INSTALLED.store(true, Ordering::Relaxed);
        true
    }
}

unsafe extern "C" fn callback(
    _proxy: CGEventTapProxy,
    event_type: u32,
    event: CGEventRef,
    _user_info: *mut c_void,
) -> CGEventRef {
    if event_type == TAP_DISABLED_BY_TIMEOUT || event_type == TAP_DISABLED_BY_USER_INPUT {
        TAP.with(|slot| {
            let tap = *slot.borrow();
            if !tap.is_null() {
                CGEventTapEnable(tap, true);
            }
        });
        // A lost key-up must not leave the modifier stuck.
        STATE.with(|slot| slot.borrow_mut().held = false);
        return event;
    }
    if unsafe { CGEventGetIntegerValueField(event, FIELD_SOURCE_USER_DATA) } == SYNTHETIC_TAG {
        return event;
    }
    if unsafe { IsSecureEventInputEnabled() } {
        return event;
    }

    match event_type {
        EVENT_KEY_DOWN => key_down(event),
        EVENT_KEY_UP => key_up(event),
        EVENT_SCROLL_WHEEL => scroll(event),
        _ => event,
    }
}

unsafe fn key_down(event: CGEventRef) -> CGEventRef {
    if unsafe { CGEventGetIntegerValueField(event, FIELD_KEYCODE) } != KEY_GRAVE as i64 {
        return event;
    }
    let flags = unsafe { CGEventGetFlags(event) };
    // Shift is allowed: "~" is the same physical key, and the replay keeps it.
    if flags & (FLAG_COMMAND | FLAG_CONTROL | FLAG_ALTERNATE | FLAG_FN) != 0 {
        return event;
    }
    if unsafe { CGEventGetIntegerValueField(event, FIELD_AUTOREPEAT) } == 1 {
        return std::ptr::null_mut();
    }
    STATE.with(|slot| {
        let mut state = slot.borrow_mut();
        state.held = true;
        state.used = false;
        state.last_dir = 0;
        state.accumulated = 0.0;
        state.sign = 0;
        state.shift = flags & FLAG_SHIFT != 0;
    });
    std::ptr::null_mut()
}

unsafe fn key_up(event: CGEventRef) -> CGEventRef {
    if unsafe { CGEventGetIntegerValueField(event, FIELD_KEYCODE) } != KEY_GRAVE as i64 {
        return event;
    }
    let (held, used, shift) = STATE.with(|slot| {
        let mut state = slot.borrow_mut();
        let was = (state.held, state.used, state.shift);
        state.held = false;
        state.used = false;
        was
    });
    if !held {
        // The panel is a non-activating panel, so AppKit may not deliver wheel
        // events to it. The tap sees every scroll: while the pointer is over
        // the open panel, scroll its scrollback and swallow the event so the
        // app underneath does not scroll instead.
        if crate::panel::is_shown() {
            let location = unsafe { CGEventGetLocation(event) };
            let main_height = crate::panel::main_screen_height();
            if crate::panel::contains_point(location.x, main_height - location.y) {
                let mut delta =
                    unsafe { CGEventGetIntegerValueField(event, FIELD_POINT_DELTA_AXIS1) } as f64;
                if delta == 0.0 {
                    delta = unsafe { CGEventGetIntegerValueField(event, FIELD_DELTA_AXIS1) } as f64;
                }
                if delta != 0.0 {
                    let lines = STATE.with(|slot| {
                        let mut state = slot.borrow_mut();
                        state.scroll_px += delta;
                        let lines = (state.scroll_px / 18.0).trunc();
                        state.scroll_px -= lines * 18.0;
                        lines as i32
                    });
                    if lines != 0 {
                        crate::term::scroll(lines);
                    }
                }
                return std::ptr::null_mut();
            }
        }
        return event;
    }
    if !used {
        post_backtick(shift);
    }
    std::ptr::null_mut()
}

unsafe fn scroll(event: CGEventRef) -> CGEventRef {
    // If a key-up was ever missed, `held` would stay true and every scroll
    // would toggle the panel instead of scrolling the terminal. Trust the
    // physical key state over our own bookkeeping.
    if unsafe { CGEventSourceKeyState(1, KEY_GRAVE) } == false {
        let was_held = STATE.with(|slot| slot.borrow().held);
        if was_held {
            STATE.with(|slot| slot.borrow_mut().held = false);
            eprintln!("[gesture] released stale hold");
        }
        return event;
    }
    let (held, momentum, phase) = STATE.with(|slot| {
        let state = slot.borrow();
        (
            state.held,
            unsafe { CGEventGetIntegerValueField(event, FIELD_MOMENTUM_PHASE) },
            unsafe { CGEventGetIntegerValueField(event, FIELD_SCROLL_PHASE) },
        )
    });
    if !held {
        // The panel is a non-activating panel, so AppKit may not deliver wheel
        // events to it. The tap sees every scroll: while the pointer is over
        // the open panel, scroll its scrollback and swallow the event so the
        // app underneath does not scroll instead.
        if crate::panel::is_shown() {
            let location = unsafe { CGEventGetLocation(event) };
            let main_height = crate::panel::main_screen_height();
            if crate::panel::contains_point(location.x, main_height - location.y) {
                let mut delta =
                    unsafe { CGEventGetIntegerValueField(event, FIELD_POINT_DELTA_AXIS1) } as f64;
                if delta == 0.0 {
                    delta = unsafe { CGEventGetIntegerValueField(event, FIELD_DELTA_AXIS1) } as f64;
                }
                if delta != 0.0 {
                    let lines = STATE.with(|slot| {
                        let mut state = slot.borrow_mut();
                        state.scroll_px += delta;
                        let lines = (state.scroll_px / 18.0).trunc();
                        state.scroll_px -= lines * 18.0;
                        lines as i32
                    });
                    if lines != 0 {
                        crate::term::scroll(lines);
                    }
                }
                return std::ptr::null_mut();
            }
        }
        return event;
    }
    // Inertial ticks after the fingers left; a fresh phase is accepted so the
    // user can reverse direction before momentum settles.
    // Inertial ticks after the fingers leave never issue commands.
    if momentum != 0 {
        return std::ptr::null_mut();
    }
    let _ = phase;

    let mut delta = unsafe { CGEventGetIntegerValueField(event, FIELD_POINT_DELTA_AXIS1) };
    if delta == 0 {
        delta = unsafe { CGEventGetIntegerValueField(event, FIELD_DELTA_AXIS1) };
    }

    let action = STATE.with(|slot| {
        let mut state = slot.borrow_mut();
        // Any scroll during the hold suppresses the backtick replay.
        state.used = true;
        if delta == 0 {
            return None;
        }
        let sign = if delta < 0 { -1 } else { 1 };
        if sign != state.sign {
            state.accumulated = delta as f64;
        } else {
            state.accumulated += delta as f64;
        }
        state.sign = sign;
        if state.accumulated.abs() < SCROLL_THRESHOLD {
            return None;
        }
        // Negative accumulation = content scrolls down = show (natural trackpads).
        let direction = if state.accumulated < 0.0 { -1 } else { 1 };
        state.accumulated = 0.0;
        // Repeat scrolling in the same direction is a no-op; reversing direction
        // in the same hold issues the opposite command.
        if direction == state.last_dir {
            return None;
        }
        state.last_dir = direction;
        Some(direction < 0)
    });

    if let Some(show) = action {
        eprintln!("[gesture] {}", if show { "show" } else { "hide" });
        // Defer the window work: glides need the run loop, and the tap callback
        // may still have a queue of scroll events behind it.
        crate::panel::after(0.0, move || {
            if show {
                crate::panel::request_show();
            } else {
                crate::panel::request_hide();
            }
        });
    }
    std::ptr::null_mut()
}

fn post_backtick(shift: bool) {
    unsafe {
        for down in [true, false] {
            let event = CGEventCreateKeyboardEvent(std::ptr::null_mut(), KEY_GRAVE, down);
            if event.is_null() {
                continue;
            }
            if shift {
                let flags = CGEventGetFlags(event) | FLAG_SHIFT;
                // Keyboard events created bare have no flags; this keeps ~ as ~.
                CGEventSetFlags(event, flags);
            }
            CGEventSetIntegerValueField(event, FIELD_SOURCE_USER_DATA, SYNTHETIC_TAG);
            CGEventPost(0, event);
        }
    }
}

/// Test-only: drive the real tap with a held key plus a scroll and release.
pub fn selftest_sequence() {
    unsafe {
        let down = CGEventCreateKeyboardEvent(std::ptr::null_mut(), KEY_GRAVE, true);
        CGEventPost(0, down);
    }
    crate::panel::after(0.05, || unsafe {
        let scroll = CGEventCreateScrollWheelEvent2(std::ptr::null_mut(), 0, 2, 0, -10, 0);
        if !scroll.is_null() {
            CGEventPost(0, scroll);
        }
    });
    crate::panel::after(0.35, || unsafe {
        let up = CGEventCreateKeyboardEvent(std::ptr::null_mut(), KEY_GRAVE, false);
        CGEventPost(0, up);
    });
}
