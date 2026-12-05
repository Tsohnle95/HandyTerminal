//! Panel geometry and lifecycle.
//!
//! Design: the window keeps its full open height for its whole life. Showing and
//! hiding slide it vertically through the screen edge; the window is never
//! resized, so the terminal grid is never resized during a glide (no SIGWINCH,
//! no reflow, no redraw) and no per-frame Accessibility IPC is needed.

use std::cell::RefCell;
use std::ffi::c_void;
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Mutex;

use objc2::rc::Retained;
use objc2::runtime::AnyObject;
use objc2::ClassType;
use objc2::{define_class, msg_send, sel, MainThreadMarker, MainThreadOnly};
use objc2_app_kit::{
    NSApplication, NSBackingStoreType, NSColor, NSEvent, NSImage, NSMenu, NSMenuItem, NSPanel,
    NSScreen, NSStatusBar, NSStatusItem, NSVariableStatusItemLength, NSView,
    NSVisualEffectBlendingMode, NSVisualEffectMaterial, NSVisualEffectState, NSVisualEffectView,
    NSWindowCollectionBehavior, NSWindowStyleMask, NSWorkspace, NSWorkspaceDidWakeNotification,
};
use objc2_core_graphics::CGColor;
use objc2_foundation::{NSNotification, NSNumber, NSPoint, NSRect, NSSize, NSString};
use objc2_quartz_core::{
    kCAMediaTimingFunctionLinear, CABasicAnimation, CALayer, CAMediaTiming, CAMediaTimingFunction,
    CATransaction,
};

/// Vertical gap kept between the panel's bottom edge and the menu bar.
const TOP_GAP: f64 = 0.0;

type CFTypeRef = *const c_void;

#[link(name = "CoreGraphics", kind = "framework")]
extern "C" {
    fn CGWindowListCopyWindowInfo(option: u32, relative_to: u32) -> CFTypeRef;
    static kCGWindowLayer: CFTypeRef;
    static kCGWindowBounds: CFTypeRef;
    static kCGWindowAlpha: CFTypeRef;
}

#[link(name = "CoreFoundation", kind = "framework")]
extern "C" {
    fn CFArrayGetCount(array: CFTypeRef) -> isize;
    fn CFArrayGetValueAtIndex(array: CFTypeRef, index: isize) -> CFTypeRef;
    fn CFDictionaryGetValue(dict: CFTypeRef, key: CFTypeRef) -> CFTypeRef;
    fn CFNumberGetValue(number: CFTypeRef, kind: i32, value: *mut c_void) -> bool;
    fn CFStringCreateWithCString(
        alloc: *const c_void,
        c_str: *const std::ffi::c_char,
        encoding: u32,
    ) -> CFTypeRef;
    fn CFRelease(value: CFTypeRef);
}

const UTF8: u32 = 0x0800_0100;
const NUMBER_DOUBLE: i32 = 13;

/// Height of the menu bar if it is actually drawn on this screen. With the
/// bar set to auto-hide, `visibleFrame` reports no reservation while the bar
/// still draws over the top of windows — so the bar window itself is the only
/// reliable signal.
fn visible_menu_bar_height(screen: NSRect, main_height: f64) -> Option<f64> {
    let sx = screen.origin.x;
    let sy = main_height - (screen.origin.y + screen.size.height);
    let sw = screen.size.width;
    unsafe {
        let list = CGWindowListCopyWindowInfo(1, 0);
        if list.is_null() {
            return None;
        }
        let mut height: Option<f64> = None;
        for index in 0..CFArrayGetCount(list) {
            let window = CFArrayGetValueAtIndex(list, index);
            if dict_number(window, kCGWindowLayer).unwrap_or(0.0) != 24.0 {
                continue;
            }
            if dict_number(window, kCGWindowAlpha).unwrap_or(0.0) <= 0.5 {
                continue;
            }
            let Some((x, y, w, h)) = dict_bounds(window) else {
                continue;
            };
            let overlaps_x = x < sx + sw && x + w > sx;
            if overlaps_x && y <= sy + 2.0 && (15.0..=80.0).contains(&h) {
                height = Some(height.map_or(h, |current: f64| current.max(h)));
            }
        }
        CFRelease(list);
        height
    }
}

unsafe fn dict_number(dict: CFTypeRef, key: CFTypeRef) -> Option<f64> {
    let value = unsafe { CFDictionaryGetValue(dict, key) };
    if value.is_null() {
        return None;
    }
    let mut out = 0.0f64;
    let ok = unsafe { CFNumberGetValue(value, NUMBER_DOUBLE, &mut out as *mut f64 as *mut c_void) };
    ok.then_some(out)
}

unsafe fn dict_bounds(dict: CFTypeRef) -> Option<(f64, f64, f64, f64)> {
    let bounds = unsafe { CFDictionaryGetValue(dict, kCGWindowBounds) };
    if bounds.is_null() {
        return None;
    }
    let get = |name: &str| -> Option<f64> {
        let c_name = std::ffi::CString::new(name).ok()?;
        let key = unsafe { CFStringCreateWithCString(std::ptr::null(), c_name.as_ptr(), UTF8) };
        if key.is_null() {
            return None;
        }
        let value = unsafe { CFDictionaryGetValue(bounds, key) };
        unsafe { CFRelease(key) };
        if value.is_null() {
            return None;
        }
        let mut out = 0.0f64;
        let ok =
            unsafe { CFNumberGetValue(value, NUMBER_DOUBLE, &mut out as *mut f64 as *mut c_void) };
        ok.then_some(out)
    };
    Some((get("X")?, get("Y")?, get("Width")?, get("Height")?))
}

define_class!(
    // SAFETY: NSPanel has no subclassing requirements beyond main-thread use.
    #[unsafe(super(NSPanel))]
    #[thread_kind = MainThreadOnly]
    #[name = "HTPanel"]
    struct HTPanel;

    impl HTPanel {
        /// Borderless windows refuse key status by default; a terminal needs it.
        #[unsafe(method(canBecomeKeyWindow))]
        fn can_become_key_window(&self) -> bool {
            true
        }

        #[unsafe(method(canBecomeMainWindow))]
        fn can_become_main_window(&self) -> bool {
            true
        }

        #[unsafe(method(togglePanel:))]
        fn toggle_panel(&self, _sender: &AnyObject) {
            PANEL.with(|slot| {
                if let Some(panel) = slot.borrow().as_ref() {
                    let mut panel = panel.borrow_mut();
                    if panel.shown {
                        panel.hide();
                    } else if let Some(mtm) = MainThreadMarker::new() {
                        panel.show(mtm);
                    }
                }
            });
        }

        #[unsafe(method(newTab:))]
        fn new_tab(&self, _sender: &AnyObject) {
            if let Some((cols, rows)) = crate::view::grid_size() {
                let _ = crate::term::new_tab(cols, rows);
            }
            request_show();
        }

        #[unsafe(method(restartShell:))]
        fn restart_shell(&self, _sender: &AnyObject) {
            crate::term::restart_tab(crate::term::active_index());
        }

        #[unsafe(method(wakeUp:))]
        fn wake_up(&self, _notification: &NSNotification) {
            eprintln!("[panel] system wake");
            crate::term::restart_idle_after_wake();
            crate::view::request_redraw();
        }

        /// Allow the panel to park completely above the screen while hidden.
        /// AppKit otherwise forces part of the window back on screen.
        #[unsafe(method(constrainFrameRect:toScreen:))]
        fn constrain_frame_rect(&self, frame_rect: NSRect, _screen: *mut AnyObject) -> NSRect {
            frame_rect
        }
    }
);

struct Panel {
    window: Retained<HTPanel>,
    term_view: Retained<crate::view::HTermView>,
    mask: Retained<CALayer>,
    shown_rect: NSRect,
    duration: f64,
    shown: bool,
}

static DURATION_MS: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(260);

/// Test/diagnostic override for the reveal duration.
pub fn set_duration(duration: f64) {
    DURATION_MS.store(
        (duration * 1000.0) as u64,
        std::sync::atomic::Ordering::Relaxed,
    );
}

thread_local! {
    static PANEL: RefCell<Option<Rc<RefCell<Panel>>>> = const { RefCell::new(None) };
    static STATUS_ITEM: RefCell<Option<Retained<NSStatusItem>>> = const { RefCell::new(None) };
}

// Panel state that *other threads* read. `PANEL` above is a main-thread
// thread-local, so reaching `shown`/`frame` through it returned "no panel" from
// the 1 Hz refresh thread and from the gesture tap: the repaint net and the
// wheel-over-panel scroll path were silently dead. Publish what outsiders need
// through atomics/a mutex instead.
static SHOWN: AtomicBool = AtomicBool::new(false);
static FRAME: Mutex<[f64; 4]> = Mutex::new([0.0; 4]);
static MAIN_HEIGHT: AtomicU64 = AtomicU64::new(0);

fn publish_shown(shown: bool) {
    SHOWN.store(shown, Ordering::Relaxed);
}

fn publish_frame(frame: NSRect) {
    if let Ok(mut slot) = FRAME.lock() {
        *slot = [
            frame.origin.x,
            frame.origin.y,
            frame.size.width,
            frame.size.height,
        ];
    }
}

fn publish_main_height(height: f64) {
    MAIN_HEIGHT.store(height.to_bits(), Ordering::Relaxed);
}

impl Panel {
    fn install(mtm: MainThreadMarker) -> Rc<RefCell<Panel>> {
        let (shown_rect, _, reserved) = geometry(mtm);
        crate::view::set_content_top(reserved);

        // A nonactivating panel can become key without activating the app, so
        // the dropdown takes keyboard input while the previous app stays
        // active (and keeps focus when the panel closes).
        let style = NSWindowStyleMask::Borderless | NSWindowStyleMask::NonactivatingPanel;
        let window: Retained<HTPanel> = unsafe {
            let init = HTPanel::alloc(mtm).set_ivars(());
            let window: Option<Retained<HTPanel>> = msg_send![
                super(init),
                initWithContentRect: shown_rect,
                styleMask: style,
                backing: NSBackingStoreType::Buffered,
                defer: false
            ];
            window.expect("failed to create the panel window")
        };

        unsafe {
            let _: () = msg_send![&*window, setOpaque: false];
            window.setBackgroundColor(Some(&NSColor::clearColor()));
            window.setHasShadow(false);
            window.setReleasedWhenClosed(false);
            let _: () = msg_send![&*window, setBecomesKeyOnlyIfNeeded: false];
            window.setFloatingPanel(true);
            window.setMovable(false);
            window.setIgnoresMouseEvents(false);
            // Floating level: above normal windows, below the menu bar, so the
            // glide emerges from under the menu bar.
            let _: () = msg_send![&*window, setLevel: 3isize];
            window.setCollectionBehavior(
                NSWindowCollectionBehavior::CanJoinAllSpaces
                    | NSWindowCollectionBehavior::CanJoinAllApplications
                    | NSWindowCollectionBehavior::FullScreenAuxiliary
                    | NSWindowCollectionBehavior::IgnoresCycle,
            );
        }

        // Menu-bar item: the app is a background agent, so this is the only way
        // to show it, open a tab, recover a shell, or quit without a terminal.
        {
            let bar = NSStatusBar::systemStatusBar();
            let item = bar.statusItemWithLength(NSVariableStatusItemLength);
            if let Some(button) = item.button(mtm) {
                if let Some(image) = NSImage::imageWithSystemSymbolName_accessibilityDescription(
                    &NSString::from_str("terminal"),
                    None,
                ) {
                    image.setTemplate(true);
                    button.setImage(Some(&image));
                } else {
                    button.setTitle(&NSString::from_str("HT"));
                }
            }
            let menu = NSMenu::new(mtm);
            let show = unsafe {
                NSMenuItem::initWithTitle_action_keyEquivalent(
                    NSMenuItem::alloc(mtm),
                    &NSString::from_str("Show / Hide Panel"),
                    Some(sel!(togglePanel:)),
                    &NSString::from_str(""),
                )
            };
            let new_tab = unsafe {
                NSMenuItem::initWithTitle_action_keyEquivalent(
                    NSMenuItem::alloc(mtm),
                    &NSString::from_str("New Tab"),
                    Some(sel!(newTab:)),
                    &NSString::from_str("t"),
                )
            };
            let restart = unsafe {
                NSMenuItem::initWithTitle_action_keyEquivalent(
                    NSMenuItem::alloc(mtm),
                    &NSString::from_str("Restart Shell"),
                    Some(sel!(restartShell:)),
                    &NSString::from_str("r"),
                )
            };
            let quit = unsafe {
                NSMenuItem::initWithTitle_action_keyEquivalent(
                    NSMenuItem::alloc(mtm),
                    &NSString::from_str("Quit HandyTerminal"),
                    Some(sel!(terminate:)),
                    &NSString::from_str("q"),
                )
            };
            for entry in [&show, &new_tab, &restart] {
                unsafe { entry.setTarget(Some(as_any(&*window))) };
            }
            let app = NSApplication::sharedApplication(mtm);
            unsafe { quit.setTarget(Some(as_any(&*app))) };
            menu.addItem(&show);
            menu.addItem(&new_tab);
            menu.addItem(&restart);
            menu.addItem(&NSMenuItem::separatorItem(mtm));
            menu.addItem(&quit);
            item.setMenu(Some(&menu));
            STATUS_ITEM.with(|slot| *slot.borrow_mut() = Some(item));
            eprintln!("[panel] menu-bar item installed");
        }

        // A long-lived shell can wedge across sleep/wake; replace idle shells.
        {
            let center = NSWorkspace::sharedWorkspace().notificationCenter();
            unsafe {
                center.addObserver_selector_name_object(
                    as_any(&*window),
                    sel!(wakeUp:),
                    Some(NSWorkspaceDidWakeNotification),
                    None,
                );
            }
        }

        // Content is a fixed window with a sliding layer inside it: the
        // compositor animates one layer at display refresh, instead of the app
        // moving the window every frame (which stutters under game load).
        let content_bounds = NSRect::new(NSPoint::new(0.0, 0.0), window.frame().size);
        let container = NSView::initWithFrame(NSView::alloc(mtm), content_bounds);
        container.setWantsLayer(true);
        window.setContentView(Some(&container));

        let content =
            NSVisualEffectView::initWithFrame(NSVisualEffectView::alloc(mtm), content_bounds);
        content.setMaterial(NSVisualEffectMaterial::HUDWindow);
        content.setBlendingMode(NSVisualEffectBlendingMode::BehindWindow);
        content.setState(NSVisualEffectState::Active);
        container.addSubview(&content);

        // Terminal on top of the vibrancy; it draws its own translucent fill.
        let (term_view, cols, rows) = crate::view::create(mtm, content_bounds);
        term_view.setAutoresizingMask(
            objc2_app_kit::NSAutoresizingMaskOptions::ViewWidthSizable
                | objc2_app_kit::NSAutoresizingMaskOptions::ViewHeightSizable,
        );
        content.addSubview(&term_view);
        if let Err(err) = crate::term::start(cols, rows) {
            eprintln!("[term] failed to start shell: {err}");
        }
        // Keep the effect view pinned to the window for later resizes.
        content.setAutoresizingMask(
            objc2_app_kit::NSAutoresizingMaskOptions::ViewWidthSizable
                | objc2_app_kit::NSAutoresizingMaskOptions::ViewHeightSizable,
        );

        // Top-anchored mask: the panel keeps its final window frame and the
        // visible area grows downward from the top edge, linearly. This is the
        // kitty-style reveal (top line first), not a layer translation.
        let mask = unsafe {
            let mask: Retained<CALayer> = msg_send![CALayer::class(), new];
            let white = CGColorCreateGenericRGB(1.0, 1.0, 1.0, 1.0);
            if !white.is_null() {
                mask.setBackgroundColor(Some(&*(white as *const CGColor)));
                CGColorRelease(white);
            }
            mask.setAnchorPoint(objc2_core_foundation::CGPoint::new(0.5, 1.0));
            mask.setPosition(objc2_core_foundation::CGPoint::new(
                content_bounds.size.width / 2.0,
                content_bounds.size.height,
            ));
            mask.setBounds(objc2_core_foundation::CGRect::new(
                objc2_core_foundation::CGPoint::new(0.0, 0.0),
                objc2_core_foundation::CGSize::new(content_bounds.size.width, 0.0),
            ));
            if let Some(layer) = container.layer() {
                layer.setMask(Some(&mask));
            }
            mask
        };

        let panel = Rc::new(RefCell::new(Panel {
            window,
            term_view,
            mask,
            shown_rect,
            duration: DURATION_MS.load(std::sync::atomic::Ordering::Relaxed) as f64 / 1000.0,
            shown: false,
        }));

        PANEL.with(|slot| {
            *slot.borrow_mut() = Some(panel.clone());
        });

        panel
    }

    fn show(&mut self, mtm: MainThreadMarker) {
        let (shown, _, reserved) = geometry(mtm);
        let screen = screen_under_pointer(mtm);
        let visible = screen.visibleFrame();
        let full = screen.frame();
        let reserved_floor =
            (full.origin.y + full.size.height - (visible.origin.y + visible.size.height)).max(0.0);
        crate::view::set_content_top(reserved);
        eprintln!("[panel] content inset {reserved:.0}px (reserved floor {reserved_floor:.0})");
        self.shown_rect = shown;
        // With the menu bar set to auto-hide it can appear a moment *after* the
        // panel (the pointer lands at the top edge), so the initial measurement
        // sees no bar. Re-check shortly after the reveal and push the content
        // down rather than let the tab strip sit under the bar.
        let screen_frame = screen.frame();
        for delay in [0.3, 0.8, 1.5] {
            after(delay, move || {
                if !is_shown() {
                    return;
                }
                let inset = reserved_floor.max(
                    visible_menu_bar_height(screen_frame, main_screen_height()).unwrap_or(0.0),
                );
                crate::view::set_content_top(inset);
            });
        }
        if self.shown {
            // Trust the window, not the flag. The system can order the window
            // out behind our back (display sleep or unplug, a Space change);
            // `shown` would then keep every later show a no-op and the panel
            // would be invisible until the user hid it first. A panel the app
            // thinks is open but that is not on screen is unrecoverable by the
            // gesture, so re-show it instead of returning.
            let visible: objc2::runtime::Bool = unsafe { msg_send![&*self.window, isVisible] };
            if visible.as_bool() {
                return;
            }
            self.shown = false;
            publish_shown(false);
        }
        self.window.setFrame_display(shown, false);
        // The last tab may have been closed while hidden; make sure there is a
        // session to show.
        if crate::term::tab_count() == 0 {
            if let Some((cols, rows)) = crate::view::grid_size() {
                let _ = crate::term::new_tab(cols, rows);
            }
        }
        {
            self.window.makeKeyAndOrderFront(None);
            self.window.makeFirstResponder(Some(&self.term_view));
            self.window.makeKeyWindow();
        }
        self.window.setIgnoresMouseEvents(false);
        self.shown = true;
        publish_shown(true);
        publish_frame(shown);
        publish_main_height(screen.frame().size.height);
        // The mask lives in the container layer, whose height is the window
        // height. Re-anchor it for the screen we are opening on: a stale
        // position from the install-time screen leaves the bottom rows masked
        // out when this panel is shorter.
        CATransaction::begin();
        CATransaction::setDisableActions(true);
        self.mask.setPosition(objc2_core_foundation::CGPoint::new(
            shown.size.width / 2.0,
            shown.size.height,
        ));
        self.mask.setBounds(objc2_core_foundation::CGRect::new(
            objc2_core_foundation::CGPoint::new(0.0, 0.0),
            objc2_core_foundation::CGSize::new(shown.size.width, 0.0),
        ));
        CATransaction::commit();
        animate_mask(&self.mask, 0.0, shown.size.height, self.duration);
    }

    fn hide(&mut self) {
        if !self.shown {
            return;
        }
        crate::view::dismiss_search();
        self.shown = false;
        publish_shown(false);
        self.window.setIgnoresMouseEvents(true);
        animate_mask(&self.mask, self.shown_rect.size.height, 0.0, self.duration);
        after(self.duration + 0.05, move || {
            PANEL.with(|slot| {
                if let Some(panel) = slot.borrow().as_ref() {
                    let panel = panel.borrow();
                    if !panel.shown {
                        panel.window.orderOut(None);
                    }
                }
            });
        });
    }

    fn toggle(&mut self, mtm: MainThreadMarker) {
        if self.shown {
            self.hide();
        } else {
            self.show(mtm);
        }
    }
}

fn as_any<T: objc2::Message>(object: &T) -> &objc2::runtime::AnyObject {
    unsafe { &*(object as *const T as *const objc2::runtime::AnyObject) }
}

extern "C" {
    fn CGColorCreateGenericRGB(red: f64, green: f64, blue: f64, alpha: f64) -> *mut c_void;
    fn CGColorRelease(color: *mut c_void);
}

/// Animate the top-anchored mask height. Linear on purpose; `fillMode`
/// backwards keeps the closed height until the animation really starts, so a
/// late-appearing window can never skip the reveal.
fn animate_mask(mask: &CALayer, from: f64, to: f64, duration: f64) {
    let key = NSString::from_str("bounds.size.height");
    let animation = CABasicAnimation::animationWithKeyPath(Some(&key));
    let from_number = NSNumber::numberWithDouble(from);
    let to_number = NSNumber::numberWithDouble(to);
    unsafe {
        animation.setFromValue(Some(as_any(&*from_number)));
        animation.setToValue(Some(as_any(&*to_number)));
    }
    animation.setDuration(duration);
    let timing = CAMediaTimingFunction::functionWithName(unsafe { kCAMediaTimingFunctionLinear });
    animation.setTimingFunction(Some(&timing));

    // Model value is the target so layout/hit-testing match the end state.
    CATransaction::begin();
    CATransaction::setDisableActions(true);
    let bounds = mask.bounds();
    mask.setBounds(objc2_core_foundation::CGRect::new(
        objc2_core_foundation::CGPoint::new(0.0, 0.0),
        objc2_core_foundation::CGSize::new(bounds.size.width, to),
    ));
    CATransaction::commit();

    mask.removeAnimationForKey(&NSString::from_str("reveal"));
    mask.addAnimation_forKey(&animation, Some(&NSString::from_str("reveal")));
}

/// Presentation height of the mask, for motion tests.
pub fn mask_presentation_height() -> Option<f64> {
    PANEL.with(|slot| {
        let slot = slot.borrow();
        let panel = slot.as_ref()?;
        let panel = panel.borrow();
        unsafe {
            panel
                .mask
                .presentationLayer()
                .map(|presentation| presentation.bounds().size.height)
        }
    })
}

pub fn panel_height() -> f64 {
    PANEL.with(|slot| {
        slot.borrow()
            .as_ref()
            .map(|panel| panel.borrow().shown_rect.size.height)
            .unwrap_or(0.0)
    })
}

fn geometry(mtm: MainThreadMarker) -> (NSRect, NSRect, f64) {
    let screen = screen_under_pointer(mtm);
    let visible = screen.visibleFrame();
    let full = screen.frame();

    let height = (visible.size.height * crate::config::get().height_fraction).round();
    let width = visible.size.width;
    let x = visible.origin.x;

    // visibleFrame always reserves the menu-bar strip, even when a fullscreen
    // app has hidden the bar, which left a 30 px gap at the top. Only inset when
    // the bar is actually visible and on this screen.
    let full_top = full.origin.y + full.size.height;
    let main_height = NSScreen::mainScreen(mtm)
        .map(|main| main.frame().size.height)
        .unwrap_or(0.0);
    // `visibleFrame`'s reservation is the reliable floor for a normal menu bar;
    // the bar-window probe also covers auto-hide (which reports no reservation
    // until the bar slides in). Taking both means a probe miss can never put the
    // tab strip under the bar, while a fullscreen Space (no reservation, no bar)
    // still starts at the very top.
    let reserved = (full_top - (visible.origin.y + visible.size.height)).max(0.0);
    let content_top = reserved.max(visible_menu_bar_height(full, main_height).unwrap_or(0.0));

    // The window is always flush with the true screen top. The menu-bar strip
    // is reserved *inside* the panel instead: when a bar is present it covers
    // that strip, and when it is absent the strip is panel background, never a
    // gap showing the app underneath. This also means the tab text can never be
    // cut off by the bar.
    let shown = NSRect::new(
        NSPoint::new(x, full_top - height - TOP_GAP),
        NSSize::new(width, height),
    );
    // Entirely above the display. The menu bar hides the crossing, and the
    // window server clips the rest, so nothing is visible while parked.
    let hidden = NSRect::new(
        NSPoint::new(x, full.origin.y + full.size.height),
        NSSize::new(width, height),
    );
    (shown, hidden, content_top)
}

fn screen_under_pointer(mtm: MainThreadMarker) -> Retained<NSScreen> {
    let pointer = NSEvent::mouseLocation();
    let screens = NSScreen::screens(mtm);
    for index in 0..screens.count() {
        let screen = screens.objectAtIndex(index);
        let frame = screen.frame();
        let inside_x = pointer.x >= frame.origin.x && pointer.x < frame.origin.x + frame.size.width;
        let inside_y =
            pointer.y >= frame.origin.y && pointer.y < frame.origin.y + frame.size.height;
        if inside_x && inside_y {
            return screen;
        }
    }
    NSScreen::mainScreen(mtm).expect("no screen available")
}

pub fn install(mtm: MainThreadMarker) {
    Panel::install(mtm);
}

pub fn toggle(mtm: MainThreadMarker) {
    PANEL.with(|slot| {
        if let Some(panel) = slot.borrow().as_ref() {
            panel.borrow_mut().toggle(mtm);
        }
    });
}

/// Gesture entry points (main thread only).

pub fn request_show() {
    if let Some(mtm) = MainThreadMarker::new() {
        PANEL.with(|slot| {
            if let Some(panel) = slot.borrow().as_ref() {
                panel.borrow_mut().show(mtm);
            }
        });
    }
}

pub fn request_hide() {
    PANEL.with(|slot| {
        if let Some(panel) = slot.borrow().as_ref() {
            panel.borrow_mut().hide();
        }
    });
}

/// Hotkey entry point; Carbon event handlers run on the main thread.
pub fn toggle_from_hotkey() {
    eprintln!("[hotkey] toggle requested");
    if let Some(mtm) = MainThreadMarker::new() {
        toggle(mtm);
        eprintln!("[hotkey] state after toggle: {}", debug_state());
        after(0.6, || eprintln!("[hotkey] settled: {}", debug_state()));
    }
}

/// Height of the main screen, used to convert CG event coordinates (top-left)
/// into AppKit coordinates (bottom-left). Readable from any thread; the value
/// is published on the main thread and never changes under normal use.
pub fn main_screen_height() -> f64 {
    let cached = f64::from_bits(MAIN_HEIGHT.load(Ordering::Relaxed));
    if cached > 0.0 {
        return cached;
    }
    match MainThreadMarker::new() {
        Some(mtm) => {
            let height = NSScreen::mainScreen(mtm)
                .map(|screen| screen.frame().size.height)
                .unwrap_or(0.0);
            publish_main_height(height);
            height
        }
        None => 0.0,
    }
}

/// Whether the panel is open. Safe to call from any thread (the refresh tick
/// and the gesture tap both do).
pub fn is_shown() -> bool {
    SHOWN.load(Ordering::Relaxed)
}

/// Whether an AppKit screen point is inside the open panel. Called from the
/// gesture tap thread, so it must not touch main-thread state.
pub fn contains_point(x: f64, y: f64) -> bool {
    if !is_shown() {
        return false;
    }
    let Ok(frame) = FRAME.lock() else {
        return false;
    };
    let [origin_x, origin_y, width, height] = *frame;
    x >= origin_x && x < origin_x + width && y >= origin_y && y < origin_y + height
}

pub fn debug_state_pair() -> (f64, f64) {
    PANEL.with(|slot| {
        let slot = slot.borrow();
        let panel = slot.as_ref().expect("panel not installed");
        let frame = panel.borrow().window.frame();
        (frame.origin.x, frame.origin.y)
    })
}

pub fn debug_state() -> String {
    PANEL.with(|slot| {
        let slot = slot.borrow();
        let panel = slot.as_ref().expect("panel not installed");
        let panel = panel.borrow();
        let frame = panel.window.frame();
        let visible: objc2::runtime::Bool = unsafe { msg_send![&*panel.window, isVisible] };
        let key: objc2::runtime::Bool = unsafe { msg_send![&*panel.window, isKeyWindow] };
        let active: objc2::runtime::Bool = MainThreadMarker::new()
            .map(|mtm| unsafe { msg_send![&*NSApplication::sharedApplication(mtm), isActive] })
            .unwrap_or(objc2::runtime::Bool::NO);
        let front: i32 = NSWorkspace::sharedWorkspace()
            .frontmostApplication()
            .map(|app| app.processIdentifier())
            .unwrap_or(-1);
        format!(
            "shown={} visible={} key={} active={} front_pid={} origin=({:.0},{:.0}) size={:.0}x{:.0} shown_y={:.0}",
            panel.shown,
            visible.as_bool(),
            key.as_bool(),
            active.as_bool(),
            front,
            frame.origin.x,
            frame.origin.y,
            frame.size.width,
            frame.size.height,
            panel.shown_rect.origin.y
        )
    })
}

/// Run `f` on the main queue after `delay` seconds.
pub fn after(delay: f64, f: impl FnOnce() + Send + 'static) {
    use core::time::Duration;
    use dispatch2::{DispatchQueue, DispatchTime};

    let when = DispatchTime::try_from(Duration::from_secs_f64(delay)).expect("valid delay");
    DispatchQueue::main()
        .after(when, f)
        .expect("main queue accepts delayed blocks");
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The refresh tick (1 Hz repaint net) and the gesture tap live on their own
    /// threads. They must see the panel's state; reading it out of the
    /// main-thread `PANEL` thread-local always said "no panel", which silently
    /// disabled the repaint net and wheel-over-panel scrolling.
    #[test]
    fn panel_state_is_readable_off_the_main_thread() {
        publish_shown(false);
        assert!(!is_shown());
        publish_shown(true);
        let seen = std::thread::spawn(is_shown).join().expect("thread");
        assert!(seen, "other threads must see that the panel is open");

        publish_frame(NSRect::new(
            NSPoint::new(0.0, 672.0),
            NSSize::new(1920.0, 408.0),
        ));
        assert!(contains_point(10.0, 700.0));
        assert!(!contains_point(10.0, 100.0));
        publish_shown(false);
        assert!(
            !contains_point(10.0, 700.0),
            "a hidden panel must not swallow wheel events"
        );
    }
}
