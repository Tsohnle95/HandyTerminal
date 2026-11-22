//! Global hotkey: Cmd+Option+backtick via Carbon.
//!
//! Carbon event hotkeys need no TCC/Accessibility permission and are delivered
//! to the application event target on the main thread.

use std::ffi::c_void;

type OSStatus = i32;

#[repr(C)]
struct EventTypeSpec {
    event_class: u32,
    event_kind: u32,
}

#[repr(C)]
struct EventHotKeyID {
    signature: u32,
    id: u32,
}

const K_EVENT_CLASS_KEYBOARD: u32 = 0x6B65_7962; // 'keyb'
const K_EVENT_HOTKEY_PRESSED: u32 = 5;
const HOTKEY_SIGNATURE: u32 = 0x4854_4D31; // 'HTM1'
const KVK_ANSI_GRAVE: u32 = 0x32;
const CMD_KEY: u32 = 0x0100;
const OPTION_KEY: u32 = 0x0800;
const CONTROL_KEY: u32 = 0x1000;

#[link(name = "Carbon", kind = "framework")]
extern "C" {
    fn GetApplicationEventTarget() -> *mut c_void;
    fn InstallEventHandler(
        target: *mut c_void,
        handler: Option<unsafe extern "C" fn(*mut c_void, *mut c_void, *mut c_void) -> OSStatus>,
        num_types: u32,
        types: *const EventTypeSpec,
        user_data: *mut c_void,
        out_ref: *mut *mut c_void,
    ) -> OSStatus;
    fn RegisterEventHotKey(
        key_code: u32,
        modifiers: u32,
        hotkey_id: EventHotKeyID,
        target: *mut c_void,
        options: u32,
        out_ref: *mut *mut c_void,
    ) -> OSStatus;
}

unsafe extern "C" fn on_hotkey(
    _call_ref: *mut c_void,
    _event: *mut c_void,
    _user_data: *mut c_void,
) -> OSStatus {
    crate::panel::toggle_from_hotkey();
    0
}

/// Register the panel chord. Returns the Carbon status on failure.
pub fn install(chord: &str) -> Result<(), OSStatus> {
    unsafe {
        let target = GetApplicationEventTarget();

        let spec = EventTypeSpec {
            event_class: K_EVENT_CLASS_KEYBOARD,
            event_kind: K_EVENT_HOTKEY_PRESSED,
        };
        let mut handler_ref: *mut c_void = std::ptr::null_mut();
        let status = InstallEventHandler(
            target,
            Some(on_hotkey),
            1,
            &spec,
            std::ptr::null_mut(),
            &mut handler_ref,
        );
        if status != 0 {
            return Err(status);
        }

        // Temporary test hook while Hammerspoon still owns Cmd+Opt+`.
        let modifiers = if chord.contains("ctrl") {
            CONTROL_KEY | OPTION_KEY
        } else {
            CMD_KEY | OPTION_KEY
        };

        let mut hotkey_ref: *mut c_void = std::ptr::null_mut();
        let status = RegisterEventHotKey(
            KVK_ANSI_GRAVE,
            modifiers,
            EventHotKeyID {
                signature: HOTKEY_SIGNATURE,
                id: 1,
            },
            target,
            0,
            &mut hotkey_ref,
        );
        if status != 0 {
            return Err(status);
        }
    }
    Ok(())
}
