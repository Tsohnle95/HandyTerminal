//! HandyTerminal native panel.
//!
//! M0/M2: borderless vibrancy panel that slides from the top edge on
//! Cmd+Option+backtick, hosting a real PTY-backed terminal grid.
//! See `.agent/tasks/native-panel-app.md`.

mod config;
mod gesture;
mod hotkey;
mod panel;
mod term;
mod view;

use std::env;

use objc2::MainThreadMarker;
use objc2_app_kit::{NSApplication, NSApplicationActivationPolicy, NSRunningApplication};
use objc2_foundation::{NSActivityOptions, NSBundle, NSProcessInfo, NSString};

#[derive(Default)]
struct StartupOptions {
    selftest: bool,
    demo: bool,
    exec: Option<String>,
    log: Option<String>,
    hotkey: Option<String>,
    gesture_test: bool,
    tabs_test: bool,
    panel_test: bool,
    close_test: bool,
    motion_test: bool,
    dead_test: bool,
    cwd_test: bool,
    scroll_test: bool,
    search_test: bool,
    no_gesture: bool,
    duration_ms: Option<f64>,
    /// `type=<text>@<seconds>` test seam: type text into the active tab's PTY
    /// (bracketed paste, then Return) at that moment.
    typed: Vec<(String, f64)>,
}

fn main() {
    let Some(mtm) = MainThreadMarker::new() else {
        eprintln!("HandyTerminal must start on the main thread");
        std::process::exit(2);
    };

    let options = startup_options();
    let log_path = options.log.clone().unwrap_or_else(|| {
        format!(
            "{}/Library/Logs/HandyTerminal.log",
            env::var("HOME").unwrap_or_default()
        )
    });
    redirect_stderr(&log_path);
    if let Some(command) = &options.exec {
        term::set_command(command.clone());
    }

    let app = NSApplication::sharedApplication(mtm);
    app.setActivationPolicy(NSApplicationActivationPolicy::Accessory);

    // The panel never activates the app, so macOS may treat it as an idle
    // background app and App Nap it: PTY output still arrives, but the main
    // queue (and therefore repaints) is throttled, which looks like a frozen
    // terminal. Hold a user-initiated activity for the app's lifetime.
    let activity = NSProcessInfo::processInfo().beginActivityWithOptions_reason(
        NSActivityOptions::UserInitiatedAllowingIdleSystemSleep,
        &NSString::from_str("HandyTerminal keeps a live drop-down terminal"),
    );
    std::mem::forget(activity);

    // Enforce a single instance: two copies would each own a tap and a panel,
    // so one gesture could show in one and hide in the other. A test bundle
    // (`HT_TEST_SECOND_INSTANCE=1`, launched with no gesture) is the one
    // exception: it lets a change be exercised without killing the user's live
    // terminal, which is the difference between a testable fix and a guess.
    let me = std::process::id();
    let allow_second = env::var("HT_TEST_SECOND_INSTANCE").ok().as_deref() == Some("1");
    let running = NSRunningApplication::runningApplicationsWithBundleIdentifier(
        &NSString::from_str("com.tssohnle.handyterminal"),
    );
    if running
        .iter()
        .any(|app| app.processIdentifier() as u32 != me)
    {
        if allow_second {
            eprintln!("[app] second instance allowed (HT_TEST_SECOND_INSTANCE)");
        } else {
            eprintln!("[app] another HandyTerminal instance is running; exiting");
            std::process::exit(0);
        }
    }

    if NSBundle::mainBundle().bundleIdentifier().is_none() {
        eprintln!(
            "[warn] not running from a .app bundle: macOS will not activate this \
             process, so the panel cannot take keyboard focus. Build with \
             `sh app/scripts/bundle.sh` and run the bundled binary."
        );
    }

    if let Some(duration_ms) = options.duration_ms {
        panel::set_duration(duration_ms / 1000.0);
    }
    panel::install(mtm);
    // No default chord: the drop is driven by hold-` + scroll, exactly like
    // the Lua module. A chord is only registered when explicitly configured.
    let chord = options
        .hotkey
        .clone()
        .or_else(|| std::env::var("HT_HOTKEY").ok());
    match chord {
        Some(chord) => match hotkey::install(&chord) {
            Ok(()) => eprintln!("[hotkey] registered {chord}"),
            Err(status) => eprintln!("[hotkey] registration FAILED (Carbon status {status})"),
        },
        None => eprintln!("[hotkey] disabled (gesture only)"),
    }

    if !options.no_gesture {
        if gesture::install() {
            eprintln!("[gesture] tap installed (hold ` or ~ + scroll)");
        } else {
            eprintln!(
                "[gesture] no Accessibility yet; enable HandyTerminal in System Settings >              Privacy & Security > Accessibility, then it starts on its own"
            );
            retry_gesture();
        }
    }

    // Hammerspoon still owns Cmd+Opt+` while the Lua module is loaded; the
    // system delivers the chord to it and this process never sees it.
    let hammerspoon = NSRunningApplication::runningApplicationsWithBundleIdentifier(
        &NSString::from_str("org.hammerspoon.Hammerspoon"),
    );
    if hammerspoon.count() > 0 {
        eprintln!(
            "[warn] Hammerspoon is running and owns Cmd+Opt+`; quit it (or use \
             HT_HOTKEY=ctrl-alt-grave) to test the native hotkey."
        );
    }

    if options.selftest {
        selftest_schedule();
    }
    if options.demo {
        demo_schedule();
    }
    for (text, at) in options.typed.clone() {
        panel::after(at, move || term::test_type(&text));
    }
    if options.panel_test {
        panel::after(0.6, panel::request_show);
        panel::after(1.0, || {
            eprintln!("[panel-test] {}", panel::debug_state());
        });
        panel::after(2.0, || {
            let (x, y) = panel::debug_state_pair();
            eprintln!("[panel-test] frame origin=({x:.0},{y:.0})");
        });
        panel::after(14.0, || std::process::exit(0));
    }
    if options.search_test {
        panel::after(0.6, panel::request_show);
        panel::after(1.2, || crate::view::search_demo("5"));
        panel::after(1.8, || crate::view::search_next());
        panel::after(6.0, || std::process::exit(0));
    }
    if options.scroll_test {
        panel::after(0.6, panel::request_show);
        panel::after(1.4, || {
            crate::term::scroll(20);
            eprintln!(
                "[scroll-test] offset after up={:?}",
                crate::term::display_offset()
            );
        });
        panel::after(2.2, || {
            crate::term::scroll_to_bottom();
            eprintln!(
                "[scroll-test] offset after bottom={:?}",
                crate::term::display_offset()
            );
        });
        panel::after(6.0, || std::process::exit(0));
    }
    if options.cwd_test {
        panel::after(0.6, panel::request_show);
        panel::after(1.0, || {
            if let Some((cols, rows)) = view::grid_size() {
                let _ = term::new_tab_cmd(cols, rows, "cd /tmp");
            }
        });
        panel::after(1.3, || {
            if let Some((cols, rows)) = view::grid_size() {
                let _ = term::new_tab_cmd(cols, rows, "cd /usr/local");
            }
        });
        panel::after(1.9, || {
            for index in 0..term::tab_count() {
                eprintln!(
                    "[cwd-test] tab {} cwd={:?}",
                    index + 1,
                    term::tab_cwd(index)
                );
            }
        });
        panel::after(6.0, || std::process::exit(0));
    }
    if options.motion_test {
        motion_cycle(1);
    }
    if options.dead_test {
        panel::after(0.6, panel::request_show);
        panel::after(1.0, || {
            if let Some((cols, rows)) = view::grid_size() {
                let _ = term::new_tab_cmd(cols, rows, "exit");
            }
            eprintln!("[dead-test] tabs after spawn={}", term::tab_count());
        });
        panel::after(2.0, || {
            eprintln!(
                "[dead-test] after shell exit tabs={} active={}",
                term::tab_count(),
                term::active_index()
            );
            std::process::exit(0);
        });
    }
    if options.close_test {
        panel::after(0.6, panel::request_show);
        panel::after(1.2, || open_test_tab());
        panel::after(1.5, || open_test_tab());
        panel::after(2.0, || {
            let active = term::active_index();
            let remaining = {
                let closed = term::close_tab(active);
                eprintln!("[close-test] closed index {active}: {closed}");
                term::tab_count()
            };
            eprintln!(
                "[close-test] tabs={remaining} active={}",
                term::active_index()
            );
            crate::view::request_redraw();
        });
        panel::after(6.0, || std::process::exit(0));
    }
    if options.tabs_test {
        panel::after(0.5, panel::request_show);
        panel::after(1.2, || open_test_tab());
        panel::after(1.6, || open_test_tab());
        panel::after(2.0, || {
            term::select(1);
            eprintln!(
                "[tabs-test] tabs={} active={}",
                term::tab_count(),
                term::active_index()
            );
            crate::view::request_redraw();
        });
        panel::after(5.0, || {
            eprintln!("[tabs-test] done");
            std::process::exit(0);
        });
    }
    if options.gesture_test {
        panel::after(1.5, gesture::selftest_sequence);
        panel::after(4.0, || {
            println!("[gesture-test] exiting");
            std::process::exit(0);
        });
    }

    app.run();
}

/// CLI flags plus an optional `Contents/Resources/test.conf` (`key=value`).
/// The file exists because `open -n` does not forward argv and launchd will not
/// accept `launchctl setenv` from this session; it is a test seam until the real
/// TOML config lands.
fn startup_options() -> StartupOptions {
    let args: Vec<String> = env::args().skip(1).collect();
    let mut options = StartupOptions {
        selftest: args.iter().any(|arg| arg == "--selftest"),
        demo: args.iter().any(|arg| arg == "--demo"),
        ..Default::default()
    };
    if let Some(index) = args.iter().position(|arg| arg == "--exec") {
        options.exec = args.get(index + 1).cloned();
    }
    if let Some(index) = args.iter().position(|arg| arg == "--log") {
        options.log = args.get(index + 1).cloned();
    }

    if let Ok(exe) = env::current_exe() {
        if let Some(dir) = exe.parent() {
            let path = dir.join("../Resources/test.conf");
            if let Ok(text) = std::fs::read_to_string(path) {
                for line in text.lines() {
                    let line = line.trim();
                    if line.is_empty() || line.starts_with('#') {
                        continue;
                    }
                    let (key, value) = line.split_once('=').unwrap_or((line, ""));
                    let value = value.trim();
                    match key.trim() {
                        "demo" => options.demo = value == "1" || value == "true",
                        "selftest" => options.selftest = value == "1" || value == "true",
                        "exec" => options.exec = Some(value.to_string()),
                        "hotkey" => options.hotkey = Some(value.to_string()),
                        "gesture_test" => options.gesture_test = value == "1" || value == "true",
                        "tabs_test" => options.tabs_test = value == "1" || value == "true",
                        "panel_test" => options.panel_test = value == "1" || value == "true",
                        "close_test" => options.close_test = value == "1" || value == "true",
                        "motion_test" => options.motion_test = value == "1" || value == "true",
                        "dead_test" => options.dead_test = value == "1" || value == "true",
                        "cwd_test" => options.cwd_test = value == "1" || value == "true",
                        "scroll_test" => options.scroll_test = value == "1" || value == "true",
                        "search_test" => options.search_test = value == "1" || value == "true",
                        "no_gesture" => options.no_gesture = value == "1" || value == "true",
                        "duration_ms" => options.duration_ms = value.parse().ok(),
                        "type" => {
                            if let Some((text, at)) = value.rsplit_once('@') {
                                if let Ok(at) = at.parse() {
                                    options.typed.push((text.to_string(), at));
                                }
                            }
                        }
                        "log" => options.log = Some(value.to_string()),
                        _ => {}
                    }
                }
            }
        }
    }
    options
}

fn motion_sample(label: String) {
    let height = panel::panel_height();
    match panel::mask_presentation_height() {
        Some(value) => eprintln!("[motion] {label}: revealed={value:.0} of {height:.0}"),
        None => eprintln!("[motion] {label}: no mask"),
    }
}

fn motion_cycle(index: u32) {
    panel::after(0.0, panel::request_show);
    panel::after(0.07, move || motion_sample(format!("cycle {index} +70ms")));
    panel::after(0.22, move || motion_sample(format!("cycle {index} +220ms")));
    panel::after(0.45, panel::request_hide);
    panel::after(0.75, move || {
        if index < 4 {
            motion_cycle(index + 1);
        } else {
            std::process::exit(0);
        }
    });
}

fn open_test_tab() {
    if let Some((cols, rows)) = view::grid_size() {
        match term::new_tab(cols, rows) {
            Ok(index) => eprintln!(
                "[tabs-test] opened tab {} (tabs={})",
                index + 1,
                term::tab_count()
            ),
            Err(err) => eprintln!("[tabs-test] new_tab failed: {err}"),
        }
        view::request_redraw();
    }
}

fn retry_gesture() {
    // Keep checking: TCC grants are picked up without a relaunch, and the app
    // must not need one just because the user flipped the switch later.
    panel::after(2.0, || {
        if !gesture::install() {
            retry_gesture();
        } else {
            eprintln!("[gesture] tap installed after permission grant");
        }
    });
}

fn redirect_stderr(path: &str) {
    if let Ok(c_path) = std::ffi::CString::new(path) {
        unsafe {
            let file = libc::fopen(c_path.as_ptr(), c"a".as_ptr());
            if !file.is_null() {
                libc::dup2(libc::fileno(file), 2);
            }
        }
    }
}

fn selftest_schedule() {
    panel::after(0.10, || {
        panel::toggle_from_hotkey();
        println!("[selftest] requested show");
    });
    panel::after(0.20, || {
        println!("[selftest] mid-glide: {}", panel::debug_state());
    });
    panel::after(0.60, || {
        println!("[selftest] after show: {}", panel::debug_state());
    });
    panel::after(0.70, || {
        panel::toggle_from_hotkey();
        println!("[selftest] requested hide");
    });
    panel::after(1.20, || {
        println!("[selftest] after hide: {}", panel::debug_state());
        println!("[selftest] ok");
        std::process::exit(0);
    });
}

fn demo_schedule() {
    panel::after(0.25, || {
        panel::toggle_from_hotkey();
        println!("[demo] show requested");
    });
    panel::after(0.40, || {
        println!("[demo] mid-glide: {}", panel::debug_state());
    });
    panel::after(1.20, || {
        println!("[demo] open: {}", panel::debug_state());
    });
    panel::after(6.00, || {
        println!("[demo] done, exiting");
        std::process::exit(0);
    });
}
