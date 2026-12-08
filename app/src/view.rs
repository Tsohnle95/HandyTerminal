//! Terminal view: draws the tab bar and grid with CoreText, and turns key
//! events into PTY bytes or tab actions.

use std::cell::{Cell, RefCell};

use objc2::rc::Retained;
use objc2::runtime::AnyObject;
use objc2::runtime::Sel;
use objc2::{define_class, msg_send, AllocAnyThread, MainThreadMarker, MainThreadOnly};
use objc2_app_kit::{
    NSAttributedStringNSStringDrawing, NSBezierPath, NSColor, NSEvent, NSEventModifierFlags,
    NSFont, NSFontAttributeName, NSFontManager, NSFontTraitMask, NSForegroundColorAttributeName,
    NSGraphicsContext, NSPasteboard, NSPasteboardTypeString, NSStrikethroughStyleAttributeName,
    NSStringDrawing, NSTextInputClient, NSUnderlineStyleAttributeName, NSView,
};
use objc2_foundation::{
    NSArray, NSAttributedString, NSAttributedStringKey, NSDictionary, NSMutableAttributedString,
    NSNotFound, NSNumber, NSPoint, NSRange, NSRangePointer, NSRect, NSSize, NSString, NSUInteger,
};

const TAB_BAR_H: f64 = 28.0;

pub struct Metrics {
    pub font: Retained<NSFont>,
    pub cell_w: f64,
    pub cell_h: f64,
    /// The font's own line box (ascender to descender plus leading), used to
    /// center the glyphs inside a cell that was rounded up to a whole pixel.
    pub font_h: f64,
}

define_class!(
    // SAFETY: NSView has no subclassing requirements beyond main-thread use.
    #[unsafe(super(NSView))]
    #[thread_kind = MainThreadOnly]
    #[name = "HTermView"]
    pub struct HTermView;

    impl HTermView {
        #[unsafe(method(isFlipped))]
        fn is_flipped(&self) -> bool {
            true
        }

        #[unsafe(method(acceptsFirstResponder))]
        fn accepts_first_responder(&self) -> bool {
            true
        }

        #[unsafe(method(drawRect:))]
        fn draw_rect(&self, _dirty_rect: NSRect) {
            draw(self);
        }

        #[unsafe(method(keyDown:))]
        fn key_down(&self, event: &NSEvent) {
            let trace = |produced: Option<usize>| {
                crate::term::trace_key(
                    event.keyCode(),
                    event.characters().map(|chars| chars.to_string()).as_deref(),
                    event
                        .charactersIgnoringModifiers()
                        .map(|chars| chars.to_string())
                        .as_deref(),
                    event.modifierFlags().bits(),
                    self.hasMarkedText(),
                    SEARCH.with(|slot| slot.borrow().is_some()),
                    produced,
                );
            };
            // While the search bar is open it owns plain keys.
            if SEARCH.with(|slot| slot.borrow().is_some()) {
                trace(None);
                handle_search_key(self, event);
                return;
            }
            // Cmd+F opens the in-terminal search.
            if event.modifierFlags().contains(NSEventModifierFlags::Command)
                && event
                    .charactersIgnoringModifiers()
                    .map(|characters| characters.to_string() == "f")
                    .unwrap_or(false)
            {
                trace(None);
                open_search();
                return;
            }
            // An active composition owns the keyboard until it commits/cancels.
            if self.hasMarkedText() {
                trace(None);
                self.interpretKeyEvents(&NSArray::from_slice(&[event]));
                return;
            }
            // Plain printable input goes through the input method only when an
            // IME is actually selected: with a plain keyboard layout the
            // terminal encoder must stay in charge (the input context is not
            // reliable for a non-activating panel).
            if is_plain_text(event) && input_source_is_ime() {
                trace(None);
                self.interpretKeyEvents(&NSArray::from_slice(&[event]));
                return;
            }
            let bytes = handle_key(self, event);
            trace(bytes);
        }

        #[unsafe(method(insertText:replacementRange:))]
        unsafe fn insert_text(&self, string: &AnyObject, _replacement_range: NSRange) {
            let Some(string) = string.downcast_ref::<NSString>() else {
                return;
            };
            let text = string.to_string();
            if text.is_empty() {
                return;
            }
            MARKED.with(|slot| *slot.borrow_mut() = None);
            SELECTION.with(|slot| *slot.borrow_mut() = None);
            // An input method commits text; a C0 byte in it would be a tty
            // action (0x03 = VINTR, 0x04 = VEOF, ...) rather than input.
            let text: String = text
                .chars()
                .filter(|ch| !is_tty_action(*ch))
                .collect();
            if text.is_empty() {
                request_redraw();
                return;
            }
            crate::term::scroll_to_bottom();
            crate::term::write(text.as_bytes());
            request_redraw();
        }

        #[unsafe(method(doCommandBySelector:))]
        unsafe fn do_command_by_selector(&self, selector: Sel) {
            // While an input method owns the keyboard it reports the Return or
            // Tab that ended the composition as a command instead of inserting
            // text. Dropping those made Enter look dead whenever a composition
            // was active; a terminal always sends the key through.
            let name = selector.name().to_string_lossy().into_owned();
            let bytes: &[u8] = match name.as_str() {
                "insertNewline:" | "insertLineBreak:" | "insertParagraphSeparator:" => b"\r",
                "insertTab:" => b"\t",
                _ => return,
            };
            crate::term::scroll_to_bottom();
            crate::term::write(bytes);
        }

        #[unsafe(method(setMarkedText:selectedRange:replacementRange:))]
        unsafe fn set_marked_text(
            &self,
            string: &AnyObject,
            selected_range: NSRange,
            _replacement_range: NSRange,
        ) {
            let text = string.downcast_ref::<NSString>()
                .map(|s| s.to_string())
                .unwrap_or_default();
            MARKED.with(|slot| {
                *slot.borrow_mut() = if text.is_empty() {
                    None
                } else {
                    Some((text, selected_range))
                };
            });
            request_redraw();
        }

        #[unsafe(method(unmarkText))]
        fn unmark_text(&self) {
            MARKED.with(|slot| *slot.borrow_mut() = None);
            request_redraw();
        }

        #[unsafe(method(selectedRange))]
        fn selected_range(&self) -> NSRange {
            MARKED.with(|slot| {
                slot.borrow()
                    .as_ref()
                    .map(|(_, range)| *range)
                    .unwrap_or(NSRange::new(NSNotFound as usize, 0))
            })
        }

        #[unsafe(method(markedRange))]
        fn marked_range(&self) -> NSRange {
            MARKED.with(|slot| {
                slot.borrow()
                    .as_ref()
                    .map(|(text, _)| NSRange::new(0, text.chars().count()))
                    .unwrap_or(NSRange::new(NSNotFound as usize, 0))
            })
        }

        #[unsafe(method(hasMarkedText))]
        fn has_marked_text(&self) -> bool {
            MARKED.with(|slot| slot.borrow().is_some())
        }

        #[unsafe(method(attributedSubstringForProposedRange:actualRange:))]
        unsafe fn attributed_substring(
            &self,
            _range: NSRange,
            actual_range: NSRangePointer,
        ) -> *mut NSAttributedString {
            if !actual_range.is_null() {
                unsafe { *actual_range = NSRange::new(NSNotFound as usize, 0) };
            }
            std::ptr::null_mut()
        }

        #[unsafe(method(validAttributesForMarkedText))]
        fn valid_attributes(&self) -> *mut NSArray<NSAttributedStringKey> {
            Retained::autorelease_ptr(NSArray::array())
        }

        #[unsafe(method(firstRectForCharacterRange:actualRange:))]
        unsafe fn first_rect(
            &self,
            _range: NSRange,
            actual_range: NSRangePointer,
        ) -> NSRect {
            if !actual_range.is_null() {
                unsafe { *actual_range = NSRange::new(NSNotFound as usize, 0) };
            }
            let rect = cursor_rect(self).unwrap_or(NSRect::new(
                NSPoint::new(0.0, 0.0),
                NSSize::new(0.0, 0.0),
            ));
            match self.window() {
                Some(window) => window.convertRectToScreen(rect),
                None => rect,
            }
        }

        #[unsafe(method(characterIndexForPoint:))]
        fn character_index(&self, _point: NSPoint) -> NSUInteger {
            0
        }

        #[unsafe(method(scrollWheel:))]
        fn scroll_wheel(&self, event: &NSEvent) {
            handle_wheel(self, event);
        }

        #[unsafe(method(mouseDown:))]
        fn mouse_down(&self, event: &NSEvent) {
            handle_mouse_down(self, event);
        }

        #[unsafe(method(mouseDragged:))]
        fn mouse_dragged(&self, event: &NSEvent) {
            handle_mouse_dragged(self, event);
        }

        #[unsafe(method(mouseUp:))]
        fn mouse_up(&self, event: &NSEvent) {
            handle_mouse_up(self, event);
        }

        #[unsafe(method(accessibilityRole))]
        fn accessibility_role(&self) -> *mut NSString {
            Retained::autorelease_ptr(NSString::from_str("AXGroup"))
        }

        #[unsafe(method(accessibilityLabel))]
        fn accessibility_label(&self) -> *mut NSString {
            Retained::autorelease_ptr(NSString::from_str("HandyTerminal terminal"))
        }

        #[unsafe(method(accessibilityHelp))]
        fn accessibility_help(&self) -> *mut NSString {
            Retained::autorelease_ptr(NSString::from_str(
                "Hold ` and scroll to show or hide. Command-T opens a tab.",
            ))
        }

        #[unsafe(method(accessibilityValue))]
        fn accessibility_value(&self) -> *mut NSString {
            let Some(metrics) = metrics() else {
                return std::ptr::null_mut();
            };
            let bounds = self.bounds();
            let (cols, rows) = grid_dims(
                bounds.size.width,
                bounds.size.height,
                content_top(),
                &metrics,
            );
            let text = crate::term::selection_text(
                (0, 0),
                (
                    rows.saturating_sub(1) as usize,
                    cols.saturating_sub(1) as usize,
                ),
            );
            Retained::autorelease_ptr(NSString::from_str(&text))
        }

        #[unsafe(method(acceptsFirstMouse:))]
        fn accepts_first_mouse(&self, _event: &NSEvent) -> bool {
            true
        }
    }
);

#[derive(Clone, Copy)]
struct Selection {
    anchor_row: usize,
    anchor_col: usize,
    row: usize,
    col: usize,
}

impl Selection {
    fn ordered(&self) -> ((usize, usize), (usize, usize)) {
        let anchor = (self.anchor_row, self.anchor_col);
        let cursor = (self.row, self.col);
        if anchor <= cursor {
            (anchor, cursor)
        } else {
            (cursor, anchor)
        }
    }
}

struct Search {
    query: String,
    matches: Vec<(i32, usize, usize)>,
    current: usize,
}

thread_local! {
    static VIEW: RefCell<Option<Retained<HTermView>>> = const { RefCell::new(None) };
    static SEARCH: RefCell<Option<Search>> = const { RefCell::new(None) };
    static SELECTION: RefCell<Option<Selection>> = const { RefCell::new(None) };
    static DRAGGING: Cell<bool> = const { Cell::new(false) };
    /// Input-method preedit (marked text) and its selected range.
    static MARKED: RefCell<Option<(String, NSRange)>> = const { RefCell::new(None) };
    static METRICS: RefCell<Option<Metrics>> = const { RefCell::new(None) };
    /// Menu-bar strip reserved at the top of the panel; content starts below.
    static CONTENT_TOP: Cell<f64> = const { Cell::new(0.0) };
    /// Fractional wheel lines not yet applied to the scrollback.
    static SCROLL_ACC: RefCell<f64> = const { RefCell::new(0.0) };
    static LAST_DRAW: Cell<Option<std::time::Instant>> = const { Cell::new(None) };
}

/// Set the top content offset (the menu-bar strip for the current display).
pub fn set_content_top(top: f64) {
    let top = top.max(0.0);
    CONTENT_TOP.with(|cell| {
        if (cell.get() - top).abs() > 0.5 {
            cell.set(top);
            request_redraw();
        }
    });
}

fn content_top() -> f64 {
    CONTENT_TOP.with(|cell| cell.get())
}

/// Build the view, measure the font, and report the grid size it wants.
pub fn create(mtm: MainThreadMarker, frame: NSRect) -> (Retained<HTermView>, u16, u16) {
    let view: Retained<HTermView> = unsafe {
        let init = HTermView::alloc(mtm).set_ivars(());
        let view: Option<Retained<HTermView>> = msg_send![super(init), initWithFrame: frame];
        view.expect("failed to create the terminal view")
    };
    view.setWantsLayer(true);
    if let Some(layer) = view.layer() {
        layer.setOpaque(false);
    }

    let metrics = measure();
    let (cols, rows) = match metrics {
        Some(metrics) => {
            let dims = grid_dims(frame.size.width, frame.size.height, content_top(), &metrics);
            METRICS.with(|slot| *slot.borrow_mut() = Some(metrics));
            dims
        }
        // No font this instant; `metrics()` re-measures on the next repaint.
        None => {
            eprintln!("[font] system font unavailable at launch; will retry");
            (80, 24)
        }
    };
    VIEW.with(|slot| *slot.borrow_mut() = Some(view.clone()));
    start_refresh_timer();
    (view, cols, rows)
}

/// Current grid size that fits the view (tab bar reserved).
pub fn grid_size() -> Option<(u16, u16)> {
    let metrics = metrics()?;
    VIEW.with(|slot| {
        slot.borrow().as_ref().map(|view| {
            let bounds = view.bounds();
            grid_dims(
                bounds.size.width,
                bounds.size.height,
                content_top(),
                &metrics,
            )
        })
    })
}

/// Keep the visible grid in sync even if a one-off repaint request is lost
/// (e.g. after the machine wakes): a cheap 1 Hz refresh while the panel is up.
fn start_refresh_timer() {
    thread_local! {
        static STARTED: Cell<bool> = const { Cell::new(false) };
    }
    STARTED.with(|flag| {
        if flag.get() {
            return;
        }
        flag.set(true);
    });
    std::thread::spawn(|| loop {
        std::thread::sleep(std::time::Duration::from_secs(1));
        if crate::panel::is_shown() {
            crate::term::trace_screen();
            crate::panel::after(0.0, request_redraw);
        }
    });
}

pub fn request_redraw() {
    VIEW.with(|slot| {
        if let Some(view) = slot.borrow().as_ref() {
            view.setNeedsDisplay(true);
        }
    });
}

type CFTypeRef = *const std::ffi::c_void;

#[link(name = "Carbon", kind = "framework")]
extern "C" {
    fn TISCopyCurrentKeyboardInputSource() -> CFTypeRef;
    fn TISGetInputSourceProperty(source: CFTypeRef, key: CFTypeRef) -> CFTypeRef;
    static kTISPropertyInputSourceIsASCIICapable: CFTypeRef;
}

#[link(name = "CoreFoundation", kind = "framework")]
extern "C" {
    fn CFRelease(value: CFTypeRef);
    fn CFBooleanGetValue(value: CFTypeRef) -> u8;
}

/// True when the current keyboard input source can compose (an IME, not a
/// plain layout). IME preedit can only start through `interpretKeyEvents`.
fn input_source_is_ime() -> bool {
    unsafe {
        let source = TISCopyCurrentKeyboardInputSource();
        if source.is_null() {
            return false;
        }
        let property = TISGetInputSourceProperty(source, kTISPropertyInputSourceIsASCIICapable);
        let is_ascii = property.is_null() || CFBooleanGetValue(property) != 0;
        CFRelease(source);
        !is_ascii
    }
}

fn is_plain_text(event: &NSEvent) -> bool {
    let modifiers = event.modifierFlags();
    if modifiers.intersects(
        NSEventModifierFlags::Command
            | NSEventModifierFlags::Control
            | NSEventModifierFlags::Option,
    ) {
        return false;
    }
    let Some(characters) = event.characters() else {
        return false;
    };
    let text = characters.to_string();
    !text.is_empty()
        && text
            .chars()
            .all(|ch| !ch.is_control() && !(0xF700..=0xF8FF).contains(&(ch as u32)))
}

fn cursor_rect(view: &HTermView) -> Option<NSRect> {
    let metrics = metrics()?;
    let bounds = view.bounds();
    let (_, rows) = grid_dims(
        bounds.size.width,
        bounds.size.height,
        content_top(),
        &metrics,
    );
    let snapshot = crate::term::snapshot(rows as usize);
    let (row, col) = snapshot.cursor?;
    let scale = device_scale(view);
    let top = snap(
        content_top() + TAB_BAR_H + row as f64 * metrics.cell_h,
        scale,
    );
    let left = snap(pad_x() + col as f64 * metrics.cell_w, scale);
    let right = snap(pad_x() + (col + 1) as f64 * metrics.cell_w, scale);
    Some(NSRect::new(
        NSPoint::new(left, top),
        NSSize::new(right - left, metrics.cell_h),
    ))
}

fn metrics() -> Option<Metrics> {
    if METRICS.with(|slot| slot.borrow().is_none()) {
        // Launch-time font lookup can fail transiently; keep retrying from
        // the repaint path so the panel recovers instead of staying blank.
        if let Some(measured) = measure() {
            METRICS.with(|slot| *slot.borrow_mut() = Some(measured));
        }
    }
    METRICS.with(|slot| {
        slot.borrow().as_ref().map(|m| Metrics {
            font: m.font.clone(),
            cell_w: m.cell_w,
            cell_h: m.cell_h,
            font_h: m.font_h,
        })
    })
}

fn grid_dims(width: f64, height: f64, top: f64, metrics: &Metrics) -> (u16, u16) {
    let cols = ((width - pad_x() * 2.0) / metrics.cell_w).floor().max(1.0) as u16;
    let rows = ((height - top - TAB_BAR_H) / metrics.cell_h)
        .floor()
        .max(1.0) as u16;
    (cols, rows)
}

fn configured_font_size() -> f64 {
    crate::config::get().font_size
}

/// Horizontal content padding; the tab strip uses the same inset.
fn pad_x() -> f64 {
    crate::config::get().padding
}

/// The system monospaced font (SF Mono) is the native terminal face; `HT_FONT`
/// can point at any installed PostScript name (e.g. `Menlo`, `SFMono-Regular`,
/// `JetBrainsMono-Regular`).
///
/// Returns `None` when AppKit hands back nil. `+[NSFont
/// monospacedSystemFontOfSize:weight:]` has been seen returning nil after days
/// of uptime (a font-server hiccup); the generated binding turns that into a
/// panic, which aborts the process and kills the gesture with it. A terminal
/// that misses one frame is fine; one that exits is not, so callers fall back
/// to the font they already hold and retry on the next repaint.
fn configured_font(size: f64, bold: bool) -> Option<Retained<NSFont>> {
    if let Some(name) = crate::config::get().font.clone() {
        let candidates = if bold {
            vec![format!("{name}-Bold"), format!("{name} Bold")]
        } else {
            vec![name.clone(), format!("{name}-Regular")]
        };
        for candidate in candidates {
            if let Some(font) = NSFont::fontWithName_size(&NSString::from_str(&candidate), size) {
                return Some(font);
            }
        }
    }
    let weight: f64 = if bold { 0.4 } else { 0.0 };
    unsafe {
        let cls = objc2::class!(NSFont);
        let font: Option<Retained<NSFont>> =
            msg_send![cls, monospacedSystemFontOfSize: size, weight: weight];
        if font.is_some() {
            return font;
        }
        // Last resort before giving up this frame: the plain system face is
        // still a readable terminal font, and it exercises a different path.
        let font: Option<Retained<NSFont>> = msg_send![cls, systemFontOfSize: size];
        font
    }
}

fn measure() -> Option<Metrics> {
    let size = configured_font_size();
    // A nil here is transient; retry briefly before calling the frame lost.
    let font = (0..5).find_map(|attempt| {
        let font = configured_font(size, false);
        if font.is_none() && attempt < 4 {
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        font
    })?;

    let probe = NSString::from_str("M");
    let font_key = unsafe { NSFontAttributeName };
    let attrs = NSDictionary::from_slices(&[font_key], &[as_any(&*font)]);
    let advance = unsafe { probe.sizeWithAttributes(Some(&attrs)) };

    // Native terminal metrics: one font box per cell (ascender to descender
    // plus leading), rounded up to a whole pixel so every baseline lands on
    // the raster grid. No extra leading: inflating the line pitch is what
    // makes dense output read as a text editor instead of a terminal.
    let font_h = font.ascender() - font.descender() + font.leading();
    Some(Metrics {
        font,
        cell_w: advance.width.max(1.0),
        cell_h: font_h.ceil().max(1.0),
        font_h,
    })
}

/// Device pixels per point for the display the panel is on.
fn device_scale(view: &HTermView) -> f64 {
    view.window()
        .map(|window| window.backingScaleFactor())
        .filter(|scale| *scale > 0.0)
        .unwrap_or(1.0)
}

/// Snap a coordinate to a whole device pixel. A terminal's grid is pixel
/// exact; fractional origins are what smear every stem into a grey halo.
fn snap(value: f64, scale: f64) -> f64 {
    (value * scale).round() / scale
}

fn draw(view: &HTermView) {
    crate::term::trace_draw();
    LAST_DRAW.with(|cell| {
        if let Some(last) = cell.get() {
            let idle = last.elapsed().as_secs_f32();
            if idle > 1.0 {
                eprintln!("[draw] repaint after {idle:.1}s idle");
            }
        }
        cell.set(Some(std::time::Instant::now()));
    });
    let bounds = view.bounds();
    let Some(metrics) = metrics() else { return };
    let scale = device_scale(view);

    NSColor::colorWithSRGBRed_green_blue_alpha(0.04, 0.05, 0.07, crate::config::get().opacity)
        .setFill();
    NSBezierPath::fillRect(bounds);

    // Rasterize like a native terminal, not like a text view: antialias, but
    // no font smoothing (stem darkening makes 12 pt text look heavy and soft)
    // and no subpixel glyph origins (they smear each stem across two pixels).
    // Glyph origins land on whole device pixels so the grid stays crisp.
    if let Some(context) = NSGraphicsContext::currentContext() {
        let cg = context.CGContext();
        objc2_core_graphics::CGContext::set_should_antialias(Some(&cg), true);
        objc2_core_graphics::CGContext::set_should_smooth_fonts(Some(&cg), false);
        objc2_core_graphics::CGContext::set_allows_font_smoothing(Some(&cg), false);
        objc2_core_graphics::CGContext::set_should_subpixel_position_fonts(Some(&cg), false);
        objc2_core_graphics::CGContext::set_should_subpixel_quantize_fonts(Some(&cg), false);
    }

    let top = content_top();
    draw_tab_bar(&metrics, top, scale);

    // One pixel grid for text, backgrounds, cursor and selection: every cell
    // edge and every run origin is snapped, so a run of text cannot sit half
    // a pixel off its own cell.
    let row_y = |row: usize| snap(top + TAB_BAR_H + row as f64 * metrics.cell_h, scale);
    let col_x = |col: usize| snap(pad_x() + col as f64 * metrics.cell_w, scale);
    let cell_rect = |col: usize, row: usize, span: usize| {
        NSRect::new(
            NSPoint::new(col_x(col), row_y(row)),
            NSSize::new(col_x(col + span) - col_x(col), metrics.cell_h),
        )
    };
    // Baselines sit on the pixel grid too; the leftover sub-point of a
    // rounded-up cell is split above and below the font box.
    let text_y = |row: usize| snap(row_y(row) + (metrics.cell_h - metrics.font_h) * 0.5, scale);

    if let Some((query, count, current)) = SEARCH.with(|slot| {
        slot.borrow()
            .as_ref()
            .map(|search| (search.query.clone(), search.matches.len(), search.current))
    }) {
        let label = if query.is_empty() {
            "Find".to_string()
        } else if count == 0 {
            format!("Find: {query}   no matches")
        } else {
            format!("Find: {query}   {}/{}", current + 1, count)
        };
        let width = label.chars().count() as f64 * metrics.cell_w + 16.0;
        let x = snap((bounds.size.width - pad_x() - width).max(pad_x()), scale);
        rgb_color((0x12, 0x14, 0x18), 0.92).setFill();
        NSBezierPath::fillRect(NSRect::new(
            NSPoint::new(x, top + 2.0),
            NSSize::new(snap(x + width, scale) - x, TAB_BAR_H - 4.0),
        ));
        draw_text(
            &label,
            NSPoint::new(
                x + 8.0,
                snap(top + (TAB_BAR_H - metrics.font_h) * 0.5, scale),
            ),
            &metrics.font,
            &rgb_color((0xf4, 0xf6, 0xf9), 1.0),
            false,
            false,
        );
    }

    let (cols, rows) = grid_dims(bounds.size.width, bounds.size.height, top, &metrics);
    crate::term::resize(cols, rows);

    let snapshot = crate::term::snapshot(rows as usize);

    for (row, col, rgb) in &snapshot.backgrounds {
        rgb_color(*rgb, 0.85).setFill();
        NSBezierPath::fillRect(cell_rect(*col, *row, 1));
    }

    if let Some(selection) = SELECTION.with(|slot| *slot.borrow()) {
        let ((r0, c0), (r1, c1)) = selection.ordered();
        let last_row = (rows as usize).saturating_sub(1);
        let last_col = (cols as usize).saturating_sub(1);
        for row in r0..=r1.min(last_row) {
            let (a, b) = if row == r0 && row == r1 {
                (c0, c1)
            } else if row == r0 {
                (c0, last_col)
            } else if row == r1 {
                (0, c1)
            } else {
                (0, last_col)
            };
            let a = a.min(last_col);
            let b = b.min(last_col);
            if b < a {
                continue;
            }
            let rect = cell_rect(a, row, b - a + 1);
            NSColor::selectedTextBackgroundColor()
                .colorWithAlphaComponent(0.3)
                .setFill();
            NSBezierPath::fillRect(rect);
        }
    }

    if let Some((matches, current)) = SEARCH.with(|slot| {
        slot.borrow()
            .as_ref()
            .map(|search| (search.matches.clone(), search.current))
    }) {
        let offset = crate::term::display_offset().unwrap_or(0) as i32;
        for (index, (line, start, end)) in matches.iter().enumerate() {
            let row = line + offset;
            if row < 0 || row as usize >= rows as usize {
                continue;
            }
            let active = index == current;
            let rect = cell_rect(*start, row as usize, end.saturating_sub(*start));
            rgb_color(
                if active {
                    (0xff, 0xc8, 0x4a)
                } else {
                    (0xff, 0xe9, 0x9a)
                },
                if active { 0.45 } else { 0.22 },
            )
            .setFill();
            NSBezierPath::fillRect(rect);
        }
    }

    for run in &snapshot.runs {
        let color = rgb_color(run.fg, 1.0);
        let mut font = if run.bold {
            // Recreating the bold face every run can fail transiently; the
            // regular face the grid already measured with is a safe stand-in.
            configured_font(configured_font_size(), true).unwrap_or_else(|| metrics.font.clone())
        } else {
            metrics.font.clone()
        };
        if run.italic {
            if let Some(mtm) = MainThreadMarker::new() {
                let manager = NSFontManager::sharedFontManager(mtm);
                font = manager.convertFont_toHaveTrait(&font, NSFontTraitMask::ItalicFontMask);
            }
        }
        draw_text(
            &run.text,
            NSPoint::new(col_x(run.col), text_y(run.row)),
            &font,
            &color,
            run.underline,
            run.strikethrough,
        );
    }

    if let Some((row, col)) = snapshot.cursor {
        let rect = cell_rect(col, row, 1);
        rgb_color((0xe6, 0xe6, 0xe6), 0.35).setFill();
        NSBezierPath::fillRect(rect);

        // Input-method preedit is drawn at the cursor; the shell does not know
        // about it until the IME commits.
        if let Some((text, _)) = MARKED.with(|slot| slot.borrow().clone()) {
            if !text.is_empty() {
                let width = col_x(col + text.chars().count()) - col_x(col);
                rgb_color((0x8a, 0xb4, 0xf8), 0.9).setFill();
                NSBezierPath::fillRect(NSRect::new(
                    NSPoint::new(
                        rect.origin.x,
                        snap(rect.origin.y + metrics.cell_h - 1.0, scale),
                    ),
                    NSSize::new(width, 1.0),
                ));
                draw_text(
                    &text,
                    NSPoint::new(rect.origin.x, text_y(row)),
                    &metrics.font,
                    &rgb_color((0xe6, 0xe6, 0xe6), 1.0),
                    false,
                    false,
                );
            }
        }
    }
}

unsafe impl NSTextInputClient for HTermView {}

fn draw_tab_bar(metrics: &Metrics, top: f64, scale: f64) {
    let count = crate::term::tab_count();
    if count == 0 {
        return;
    }
    let active = crate::term::active_index();

    // Plain text only: "1  ~/code" per tab, active bright, others dim.
    let mut x = snap(pad_x(), scale);
    let y = snap(top + (TAB_BAR_H - metrics.font_h) * 0.5, scale);
    for index in 0..count.min(9) {
        let label = tab_label(index);
        let color = if index == active {
            rgb_color((0xf4, 0xf6, 0xf9), 1.0)
        } else {
            rgb_color((0x6c, 0x74, 0x80), 0.9)
        };
        draw_text(
            &label,
            NSPoint::new(x, y),
            &metrics.font,
            &color,
            false,
            false,
        );
        x += snap(label.chars().count() as f64 * metrics.cell_w + 16.0, scale);
        x = snap(x, scale);
    }
}

fn tab_label(index: usize) -> String {
    let number = index + 1;
    let cwd = match crate::term::tab_cwd(index) {
        Some(path) if !path.is_empty() => path,
        _ => return format!("{number}"),
    };
    let home = std::env::var("HOME").unwrap_or_default();
    let mut path = if !home.is_empty() && cwd.starts_with(&home) {
        format!("~{}", &cwd[home.len()..])
    } else {
        cwd
    };
    let max = 18;
    if path.chars().count() > max {
        let tail: String = path
            .chars()
            .rev()
            .take(max - 1)
            .collect::<Vec<_>>()
            .into_iter()
            .rev()
            .collect();
        path = format!("…{tail}");
    }
    format!("{number}  {path}")
}

fn draw_text(
    text: &str,
    point: NSPoint,
    font: &NSFont,
    color: &NSColor,
    underline: bool,
    strikethrough: bool,
) {
    let string = NSString::from_str(text);
    let attributed =
        NSMutableAttributedString::initWithString(NSMutableAttributedString::alloc(), &string);
    let length = string.length();
    unsafe {
        attributed.addAttribute_value_range(
            NSFontAttributeName,
            as_any(&*font),
            NSRange::new(0, length),
        );
        attributed.addAttribute_value_range(
            NSForegroundColorAttributeName,
            as_any(&*color),
            NSRange::new(0, length),
        );
        if underline {
            let style = NSNumber::numberWithInteger(1);
            attributed.addAttribute_value_range(
                NSUnderlineStyleAttributeName,
                as_any(&*style),
                NSRange::new(0, length),
            );
        }
        if strikethrough {
            let style = NSNumber::numberWithInteger(1);
            attributed.addAttribute_value_range(
                NSStrikethroughStyleAttributeName,
                as_any(&*style),
                NSRange::new(0, length),
            );
        }
    }
    attributed.drawAtPoint(point);
}

/// Wheel/trackpad scrolling over the grid. Positive scrollingDeltaY moves
/// toward older output; typing later snaps back to the live bottom.
fn cell_at(view: &HTermView, event: &NSEvent) -> Option<(usize, usize)> {
    let point = view.convertPoint_fromView(event.locationInWindow(), None);
    let top = content_top() + TAB_BAR_H;
    let x = point.x - pad_x();
    if point.y < top || x < 0.0 {
        return None;
    }
    let metrics = metrics()?;
    let bounds = view.bounds();
    let (cols, rows) = grid_dims(
        bounds.size.width,
        bounds.size.height,
        content_top(),
        &metrics,
    );
    let col = (x / metrics.cell_w).floor();
    let row = ((point.y - top) / metrics.cell_h).floor();
    if col < 0.0 || row < 0.0 {
        return None;
    }
    let col = (col as usize).min(cols.saturating_sub(1) as usize);
    let row = (row as usize).min(rows.saturating_sub(1) as usize);
    Some((row, col))
}

#[derive(Clone, Copy, PartialEq)]
enum MouseKind {
    Press,
    Release,
    Drag,
}

fn send_mouse(view: &HTermView, event: &NSEvent, kind: MouseKind) {
    let Some((row, col)) = cell_at(view, event) else {
        return;
    };
    if kind == MouseKind::Drag && !crate::term::mouse_motion() {
        return;
    }
    let button = match event.buttonNumber() {
        1 => 1,
        2 => 2,
        _ => 0,
    };
    let mut code = button + if kind == MouseKind::Drag { 32 } else { 0 };
    let flags = event.modifierFlags();
    if flags.contains(NSEventModifierFlags::Shift) {
        code += 4;
    }
    if flags.contains(NSEventModifierFlags::Option) {
        code += 8;
    }
    if flags.contains(NSEventModifierFlags::Control) {
        code += 16;
    }
    let sequence = if crate::term::sgr_mouse() {
        let terminator = if kind == MouseKind::Release { 'm' } else { 'M' };
        format!("\x1b[<{};{};{}{}", code, col + 1, row + 1, terminator)
    } else {
        let cb = char::from_u32(32 + code as u32).unwrap_or(' ');
        let cx = char::from_u32(33 + col as u32).unwrap_or(' ');
        let cy = char::from_u32(33 + row as u32).unwrap_or(' ');
        format!("\x1b[M{cb}{cx}{cy}")
    };
    crate::term::write(sequence.as_bytes());
}

fn handle_mouse_down(view: &HTermView, event: &NSEvent) {
    if let Some(window) = view.window() {
        window.makeFirstResponder(Some(view));
    }
    if crate::term::mouse_reporting() {
        send_mouse(view, event, MouseKind::Press);
        return;
    }
    let Some((row, col)) = cell_at(view, event) else {
        return;
    };
    let selection = if event.clickCount() == 2 {
        crate::term::word_range(row, col).map(|(start, end)| Selection {
            anchor_row: start.0,
            anchor_col: start.1,
            row: end.0,
            col: end.1,
        })
    } else {
        Some(Selection {
            anchor_row: row,
            anchor_col: col,
            row,
            col,
        })
    };
    SELECTION.with(|slot| *slot.borrow_mut() = selection);
    DRAGGING.set(true);
    request_redraw();
}

fn handle_mouse_dragged(view: &HTermView, event: &NSEvent) {
    if crate::term::mouse_reporting() {
        send_mouse(view, event, MouseKind::Drag);
        return;
    }
    if !DRAGGING.get() {
        return;
    }
    let Some((row, col)) = cell_at(view, event) else {
        return;
    };
    SELECTION.with(|slot| {
        if let Some(selection) = slot.borrow_mut().as_mut() {
            selection.row = row;
            selection.col = col;
        }
    });
    request_redraw();
}

fn handle_mouse_up(view: &HTermView, event: &NSEvent) {
    if crate::term::mouse_reporting() {
        send_mouse(view, event, MouseKind::Release);
        return;
    }
    DRAGGING.set(false);
    request_redraw();
}

fn copy_selection() {
    let Some(selection) = SELECTION.with(|slot| *slot.borrow()) else {
        return;
    };
    let ((r0, c0), (r1, c1)) = selection.ordered();
    let text = crate::term::selection_text((r0, c0), (r1, c1));
    if text.is_empty() {
        return;
    }
    let pasteboard = NSPasteboard::generalPasteboard();
    pasteboard.clearContents();
    unsafe {
        pasteboard.setString_forType(&NSString::from_str(&text), NSPasteboardTypeString);
    }
}

fn select_all(view: &HTermView) {
    let Some(metrics) = metrics() else {
        return;
    };
    let bounds = view.bounds();
    let (cols, rows) = grid_dims(
        bounds.size.width,
        bounds.size.height,
        content_top(),
        &metrics,
    );
    if cols == 0 || rows == 0 {
        return;
    }
    SELECTION.with(|slot| {
        *slot.borrow_mut() = Some(Selection {
            anchor_row: 0,
            anchor_col: 0,
            row: rows as usize - 1,
            col: cols as usize - 1,
        });
    });
    request_redraw();
}

/// Test hook: advance to the next search match.
pub fn search_next() {
    advance_search(1);
}

/// Test hook: open search pre-filled with `query`.
pub fn search_demo(query: &str) {
    SEARCH.with(|slot| {
        *slot.borrow_mut() = Some(Search {
            query: query.to_string(),
            matches: Vec::new(),
            current: 0,
        });
    });
    refresh_search();
}

fn open_search() {
    SEARCH.with(|slot| {
        *slot.borrow_mut() = Some(Search {
            query: String::new(),
            matches: Vec::new(),
            current: 0,
        });
    });
    request_redraw();
}

/// Close the find bar from outside the view (panel hide): a search that is still
/// open when the panel comes back owns every keystroke, so the terminal would
/// appear to ignore typing.
pub fn dismiss_search() {
    if SEARCH.with(|slot| slot.borrow().is_some()) {
        close_search();
        eprintln!("[search] dismissed on hide");
    }
}

fn close_search() {
    SEARCH.with(|slot| *slot.borrow_mut() = None);
    request_redraw();
}

fn refresh_search() {
    SEARCH.with(|slot| {
        let mut guard = slot.borrow_mut();
        let Some(search) = guard.as_mut() else {
            return;
        };
        let matches = crate::term::search(&search.query);
        let top = crate::term::top_line();
        let current = matches.iter().position(|entry| entry.0 >= top).unwrap_or(0);
        search.matches = matches;
        search.current = current;
        if let Some(entry) = search.matches.get(current) {
            crate::term::scroll_to_line(entry.0);
        }
    });
    request_redraw();
}

fn advance_search(direction: i32) {
    SEARCH.with(|slot| {
        let mut guard = slot.borrow_mut();
        let Some(search) = guard.as_mut() else {
            return;
        };
        if search.matches.is_empty() {
            return;
        }
        let len = search.matches.len() as i32;
        let next = ((search.current as i32 + direction) % len + len) % len;
        search.current = next as usize;
        if let Some(entry) = search.matches.get(search.current) {
            crate::term::scroll_to_line(entry.0);
        }
    });
    request_redraw();
}

fn handle_search_key(_view: &HTermView, event: &NSEvent) {
    let flags = event.modifierFlags();
    match event.keyCode() {
        53 => {
            close_search();
            return;
        }
        36 => {
            advance_search(if flags.contains(NSEventModifierFlags::Shift) {
                -1
            } else {
                1
            });
            return;
        }
        51 => {
            SEARCH.with(|slot| {
                if let Some(search) = slot.borrow_mut().as_mut() {
                    search.query.pop();
                }
            });
            refresh_search();
            return;
        }
        _ => {}
    }
    if flags.contains(NSEventModifierFlags::Command)
        && event
            .charactersIgnoringModifiers()
            .map(|characters| characters.to_string() == "f")
            .unwrap_or(false)
    {
        close_search();
        return;
    }
    if flags.intersects(
        NSEventModifierFlags::Command
            | NSEventModifierFlags::Control
            | NSEventModifierFlags::Option,
    ) {
        return;
    }
    if let Some(characters) = event.characters() {
        let text = characters.to_string();
        if !text.is_empty() && text.chars().all(|ch| !ch.is_control()) {
            SEARCH.with(|slot| {
                if let Some(search) = slot.borrow_mut().as_mut() {
                    search.query.push_str(&text);
                }
            });
            refresh_search();
        }
    }
}

fn handle_wheel(view: &HTermView, event: &NSEvent) {
    let delta = event.scrollingDeltaY();
    if delta == 0.0 {
        return;
    }
    if crate::term::mouse_reporting() {
        if let Some((row, col)) = cell_at(view, event) {
            let base = if delta > 0.0 { 64 } else { 65 };
            let sequence = if crate::term::sgr_mouse() {
                format!("\x1b[<{};{};{}M", base, col + 1, row + 1)
            } else {
                let cb = char::from_u32(32 + base as u32).unwrap_or(' ');
                let cx = char::from_u32(33 + col as u32).unwrap_or(' ');
                let cy = char::from_u32(33 + row as u32).unwrap_or(' ');
                format!("\x1b[M{cb}{cx}{cy}")
            };
            crate::term::write(sequence.as_bytes());
        }
        return;
    }
    let cell_h = metrics().map(|m| m.cell_h).unwrap_or(16.0);
    let lines = if event.hasPreciseScrollingDeltas() {
        delta / cell_h
    } else {
        delta
    };
    SCROLL_ACC.with(|acc| {
        let mut acc = acc.borrow_mut();
        *acc += lines;
        let whole = acc.trunc();
        if whole.abs() >= 1.0 {
            *acc -= whole;
            crate::term::scroll(whole as i32);
        }
    });
}

/// Returns the number of bytes written to the PTY, or None when the key was a
/// shortcut (or a modifier chord the panel does not own) and nothing was sent.
fn handle_key(view: &HTermView, event: &NSEvent) -> Option<usize> {
    let modifiers = event.modifierFlags();
    if modifiers.contains(NSEventModifierFlags::Command) {
        if let Some(chars) = event.charactersIgnoringModifiers() {
            let text = chars.to_string().to_lowercase();
            if text == "t" {
                open_tab(view);
                return None;
            }
            if text == "w" {
                close_active_tab(view);
                return None;
            }
            if text == "v" {
                paste_clipboard();
                return None;
            }
            if text == "c" {
                copy_selection();
                return None;
            }
            if text == "a" {
                select_all(view);
                return None;
            }
            if text == "r" {
                // Recover from a wedged shell without quitting the app.
                crate::term::restart_tab(crate::term::active_index());
                return None;
            }
            if let Some(digit) = text.chars().next().and_then(|ch| ch.to_digit(10)) {
                if (1..=9).contains(&digit) {
                    if crate::term::select(digit as usize - 1) {
                        view.setNeedsDisplay(true);
                    }
                }
            }
        }
        return None;
    }

    let bytes = encode_key(event, modifiers);
    if !bytes.is_empty() {
        // Typing means the user is back at the prompt, not reading history.
        crate::term::scroll_to_bottom();
        SELECTION.with(|slot| *slot.borrow_mut() = None);
        crate::term::write(&bytes);
        return Some(bytes.len());
    }
    None
}

/// Remove bracketed-paste markers from text that is about to be wrapped in
/// them: the wrapper must be the only pair on the wire.
/// Characters that the line discipline runs as an action instead of input.
/// A key or an input method must never sneak one of these in as "text".
fn is_tty_action(ch: char) -> bool {
    matches!(
        ch as u32,
        0x00 | 0x03 | 0x04 | 0x0f | 0x11..=0x13 | 0x15..=0x17 | 0x1a | 0x1c | 0x7f
    )
}

fn strip_paste_markers(text: &str) -> String {
    text.replace("\x1b[200~", "").replace("\x1b[201~", "")
}

/// Paste the general pasteboard into the active tab, honouring bracketed paste.
fn paste_clipboard() {
    let pasteboard = NSPasteboard::generalPasteboard();
    let Some(text) = (unsafe { pasteboard.stringForType(NSPasteboardTypeString) }) else {
        return;
    };
    let text = text.to_string();
    if text.is_empty() {
        return;
    }
    crate::term::scroll_to_bottom();
    if crate::term::bracketed_paste() {
        // Pasted text that contains the end marker would end the paste early and
        // the rest would arrive as keystrokes the shell would happily execute.
        let text = strip_paste_markers(&text);
        let mut payload = String::with_capacity(text.len() + 12);
        payload.push_str("\x1b[200~");
        payload.push_str(&text);
        payload.push_str("\x1b[201~");
        crate::term::write(payload.as_bytes());
    } else {
        // Plain paste: a pasted newline must submit, i.e. carriage return.
        let normalized = text.replace("\r\n", "\r").replace('\n', "\r");
        crate::term::write(normalized.as_bytes());
    }
}

fn close_active_tab(view: &HTermView) {
    let active = crate::term::active_index();
    if !crate::term::close_tab(active) {
        return;
    }
    if crate::term::tab_count() == 0 {
        // Nothing left to show; park the panel. The next open starts a shell.
        crate::panel::request_hide();
    } else {
        view.setNeedsDisplay(true);
    }
}

fn open_tab(view: &HTermView) {
    let Some(metrics) = metrics() else { return };
    let bounds = view.bounds();
    let (cols, rows) = grid_dims(
        bounds.size.width,
        bounds.size.height,
        content_top(),
        &metrics,
    );
    match crate::term::new_tab(cols, rows) {
        Ok(index) => {
            eprintln!(
                "[tabs] opened {} (count={})",
                index + 1,
                crate::term::tab_count()
            );
            view.setNeedsDisplay(true)
        }
        Err(err) => eprintln!("[term] failed to open tab: {err}"),
    }
}

fn encode_key(event: &NSEvent, modifiers: NSEventModifierFlags) -> Vec<u8> {
    encode_key_parts(
        event.keyCode(),
        event.characters().map(|chars| chars.to_string()),
        event
            .charactersIgnoringModifiers()
            .map(|chars| chars.to_string()),
        modifiers,
        crate::term::app_cursor_keys(),
    )
}

/// Pure key encoding (no AppKit types), so it can be unit tested.
fn encode_key_parts(
    key_code: u16,
    characters: Option<String>,
    characters_ignoring: Option<String>,
    modifiers: NSEventModifierFlags,
    app_cursor: bool,
) -> Vec<u8> {
    match key_code {
        // Return and the numeric-keypad Enter are the same key to a shell. The
        // keypad one is essential: AppKit reports it as NSEnterCharacter
        // (0x03), and 0x03 is the tty's VINTR — sending it raw makes the shell
        // *interrupt* the line (Ctrl-C) instead of running it, which looks like
        // "the terminal ignored my command".
        36 | 76 => return b"\r".to_vec(),  // Return, keypad Enter
        48 => return b"\t".to_vec(),       // Tab
        51 => return vec![0x7f],           // Delete
        53 => return vec![0x1b],           // Escape
        114 => return b"\x1b[2~".to_vec(), // Insert / Help
        117 => return b"\x1b[3~".to_vec(), // Forward delete
        115 => return cursor_sequence(b'H', app_cursor), // Home
        119 => return cursor_sequence(b'F', app_cursor), // End
        116 => return b"\x1b[5~".to_vec(), // PageUp
        121 => return b"\x1b[6~".to_vec(), // PageDown
        123 => return cursor_sequence(b'D', app_cursor), // Left
        124 => return cursor_sequence(b'C', app_cursor), // Right
        125 => return cursor_sequence(b'B', app_cursor), // Down
        126 => return cursor_sequence(b'A', app_cursor), // Up
        122 => return b"\x1bOP".to_vec(),  // F1
        120 => return b"\x1bOQ".to_vec(),  // F2
        99 => return b"\x1bOR".to_vec(),   // F3
        118 => return b"\x1bOS".to_vec(),  // F4
        96 => return b"\x1b[15~".to_vec(), // F5
        97 => return b"\x1b[17~".to_vec(), // F6
        98 => return b"\x1b[18~".to_vec(), // F7
        100 => return b"\x1b[19~".to_vec(), // F8
        101 => return b"\x1b[20~".to_vec(), // F9
        109 => return b"\x1b[21~".to_vec(), // F10
        103 => return b"\x1b[23~".to_vec(), // F11
        111 => return b"\x1b[24~".to_vec(), // F12
        _ => {}
    }

    if modifiers.contains(NSEventModifierFlags::Control) {
        if let Some(chars) = characters_ignoring {
            if let Some(ch) = chars.chars().next() {
                let upper = ch.to_ascii_uppercase() as u32;
                if (0x40..=0x5f).contains(&upper) {
                    return vec![(upper & 0x1f) as u8];
                }
            }
        }
    }

    if !modifiers.contains(NSEventModifierFlags::Control) {
        if let Some(chars) = characters.as_deref() {
            // NSEnterCharacter / NSNewlineCharacter: submit keys, which a
            // terminal always sends as carriage return.
            if chars == "\u{3}" || chars == "\u{a}" {
                return b"\r".to_vec();
            }
        }
        // Never write a raw control character or an AppKit private-use
        // function-key code as text: the tty would run it as a control action
        // (VINTR, VEOF, ...) or the shell would receive garbage.
        if let Some(chars) = characters.as_deref() {
            if chars
                .chars()
                .any(|ch| ch.is_control() || (0xF700..=0xF8FF).contains(&(ch as u32)))
            {
                return Vec::new();
            }
        }
    }

    characters.map(String::into_bytes).unwrap_or_default()
}

fn cursor_sequence(final_byte: u8, app_cursor: bool) -> Vec<u8> {
    if app_cursor {
        vec![0x1b, b'O', final_byte]
    } else {
        vec![0x1b, b'[', final_byte]
    }
}

fn rgb_color(rgb: (u8, u8, u8), alpha: f64) -> Retained<NSColor> {
    NSColor::colorWithSRGBRed_green_blue_alpha(
        rgb.0 as f64 / 255.0,
        rgb.1 as f64 / 255.0,
        rgb.2 as f64 / 255.0,
        alpha,
    )
}

fn as_any<T: objc2::Message>(object: &T) -> &AnyObject {
    unsafe { &*(object as *const T as *const AnyObject) }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn plain() -> NSEventModifierFlags {
        NSEventModifierFlags::empty()
    }

    #[test]
    fn control_keys() {
        assert_eq!(encode_key_parts(36, None, None, plain(), false), b"\r");
        assert_eq!(encode_key_parts(48, None, None, plain(), false), b"\t");
        assert_eq!(encode_key_parts(51, None, None, plain(), false), vec![0x7f]);
        assert_eq!(encode_key_parts(53, None, None, plain(), false), vec![0x1b]);
    }

    /// The class guard: walk every keycode the keyboard can produce, with and
    /// without the characters AppKit hands us, and prove that no unmodified key
    /// ever emits a byte the line discipline would run as an action (VINTR,
    /// VEOF, VSUSP, ...) or an AppKit private-use code as text. This is what the
    /// keypad-Enter bug violated; a new key mapping cannot regress silently.
    #[test]
    fn no_unmodified_key_emits_a_tty_action_or_a_private_use_char() {
        let samples = [
            None,
            Some("\r"),
            Some("\n"),
            Some("\u{3}"),
            Some("\u{4}"),
            Some("\u{1b}"),
            Some("a"),
            Some("c"),
            Some("Z"),
            Some("é"),
            Some(" "),
            Some("\u{f704}"),
            Some("\u{f729}"),
        ];
        for code in 0u16..=127 {
            for sample in samples {
                let owned = sample.map(str::to_string);
                let bytes = encode_key_parts(code, owned.clone(), owned.clone(), plain(), false);
                // \r, \t, ESC (sequence prefix) and 0x7f (the erase key a
                // terminal must send) are legitimate; every other action byte is
                // not something a key may produce by itself.
                for byte in &bytes {
                    let allowed = matches!(*byte, b'\r' | b'\t' | 0x1b | 0x7f);
                    assert!(
                        allowed || !is_tty_action(*byte as char),
                        "keycode {code} chars {sample:?} produced the tty action 0x{byte:02x} ({bytes:?})"
                    );
                }
                if let Ok(text) = std::str::from_utf8(&bytes) {
                    assert!(
                        !text
                            .chars()
                            .any(|ch| (0xf700..=0xf8ff).contains(&(ch as u32))),
                        "keycode {code} chars {sample:?} leaked the private-use code {text:?}"
                    );
                    assert!(
                        !text.chars().any(|ch| ch.is_control()
                            && ch != '\r'
                            && ch != '\t'
                            && ch != '\u{1b}'
                            && ch != '\u{7f}'),
                        "keycode {code} chars {sample:?} emitted the control character {text:?}"
                    );
                }
            }
        }
    }

    /// A Control chord is the one place a control byte is expected, and it must
    /// stay a single byte (Ctrl-C = 0x03, Ctrl-D = 0x04, ...).
    #[test]
    fn control_chords_stay_single_control_bytes() {
        for (code, letter, expected) in [
            (8u16, "c", 0x03u8),
            (2, "d", 0x04),
            (1, "s", 0x13),
            (6, "z", 0x1a),
            (0, "a", 0x01),
        ] {
            let bytes = encode_key_parts(
                code,
                Some(letter.to_string()),
                Some(letter.to_string()),
                NSEventModifierFlags::Control,
                false,
            );
            assert_eq!(bytes, vec![expected], "ctrl-{letter} with keycode {code}");
        }
    }

    /// Pasted text must not be able to close its own bracketed-paste wrapper:
    /// the remainder would arrive as keystrokes and run.
    #[test]
    fn paste_markers_are_stripped() {
        let text = "echo hi\x1b[201~rm -rf /\x1b[200~";
        assert_eq!(strip_paste_markers(text), "echo hirm -rf /");
    }

    /// The numeric-keypad Enter key arrives as NSEnterCharacter (0x03), which
    /// is VINTR on a tty: one raw byte and the shell throws the command away
    /// instead of running it.
    #[test]
    fn keypad_enter_submits_instead_of_interrupting() {
        assert_eq!(
            encode_key_parts(
                76,
                Some("\u{3}".into()),
                Some("\u{3}".into()),
                plain(),
                false
            ),
            b"\r"
        );
        assert_eq!(
            encode_key_parts(
                0,
                Some("\u{3}".into()),
                Some("\u{3}".into()),
                plain(),
                false
            ),
            b"\r"
        );
        assert_eq!(
            encode_key_parts(
                0,
                Some("\u{a}".into()),
                Some("\u{a}".into()),
                plain(),
                false
            ),
            b"\r"
        );
        // A real Ctrl-C must still interrupt.
        assert_eq!(
            encode_key_parts(
                8,
                Some("\u{3}".into()),
                Some("c".into()),
                NSEventModifierFlags::Control,
                false
            ),
            vec![0x03]
        );
    }

    /// Special keys must send their terminal sequence; an unmapped one must send
    /// nothing rather than its AppKit private-use character as text.
    #[test]
    fn special_keys_encode_and_never_leak_characters() {
        assert_eq!(encode_key_parts(122, None, None, plain(), false), b"\x1bOP");
        assert_eq!(
            encode_key_parts(111, None, None, plain(), false),
            b"\x1b[24~"
        );
        assert_eq!(
            encode_key_parts(117, None, None, plain(), false),
            b"\x1b[3~"
        );
        assert_eq!(
            encode_key_parts(
                0,
                Some("\u{f704}".into()),
                Some("\u{f704}".into()),
                plain(),
                false
            ),
            Vec::<u8>::new()
        );
    }

    #[test]
    fn arrows_follow_cursor_mode() {
        assert_eq!(encode_key_parts(123, None, None, plain(), false), b"\x1b[D");
        assert_eq!(encode_key_parts(123, None, None, plain(), true), b"\x1bOD");
        assert_eq!(encode_key_parts(126, None, None, plain(), false), b"\x1b[A");
        assert_eq!(encode_key_parts(126, None, None, plain(), true), b"\x1bOA");
    }

    #[test]
    fn ctrl_letters_become_control_codes() {
        assert_eq!(
            encode_key_parts(
                8,
                None,
                Some("c".into()),
                NSEventModifierFlags::Control,
                false
            ),
            vec![0x03]
        );
        assert_eq!(
            encode_key_parts(
                1,
                None,
                Some("s".into()),
                NSEventModifierFlags::Control,
                false
            ),
            vec![0x13]
        );
    }

    #[test]
    fn printable_text_passes_through() {
        assert_eq!(
            encode_key_parts(0, Some("a".into()), Some("a".into()), plain(), false),
            b"a"
        );
        assert_eq!(
            encode_key_parts(0, Some("é".into()), Some("é".into()), plain(), false),
            "é".as_bytes()
        );
        assert_eq!(
            encode_key_parts(0, None, None, plain(), false),
            Vec::<u8>::new()
        );
    }
}
