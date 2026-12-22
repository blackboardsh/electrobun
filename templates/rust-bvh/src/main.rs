use electrobun::{Core, Rect, WebviewOptions, WindowOptions};
use std::{sync::OnceLock, thread, time::Duration};

#[cfg(target_os = "macos")]
mod query;
#[cfg(not(target_os = "macos"))]
mod query {
    pub fn trace() -> Result<[[f32; 8]; 4], &'static str> {
        Err("Metal ray queries require an M3 or newer Mac.")
    }
}

static CORE: OnceLock<Core> = OnceLock::new();
extern "C" fn close(_: u32) {
    if let Some(core) = CORE.get() {
        let _ = core.stop_event_loop();
    }
}

fn report() -> String {
    let hits = match query::trace() {
        Ok(hits) => hits,
        Err(message) => return format!("<p>{message}</p>"),
    };
    let mut rows = String::new();
    for (i, h) in hits.iter().enumerate() {
        let result = if h[0] == 0. {
            "Miss".to_owned()
        } else {
            format!("<strong>Hit</strong> · distance {:.2} · triangle {:.0} · instance {:.0} · uv ({:.2}, {:.2})", h[1],h[2],h[3],h[4],h[5])
        };
        rows.push_str(&format!("<li><b>Ray {i}</b>{result}</li>"));
    }
    format!("<p>Four parallel rays travel along +Z toward a triangle at z = 2.</p><ul>{rows}</ul>")
}

fn show(core: &Core, paths: &electrobun::BundlePaths) -> Result<(), String> {
    core.configure_webview_runtime_from_executable_dir(paths, 0)?;
    let mut window = WindowOptions::new("BVH Ray Inspector", Rect::new(140., 100., 760., 440.));
    window.callbacks.close = Some(close);
    let id = core.create_window(window)?;
    let mut options = WebviewOptions::new(
        id,
        "about:blank",
        Rect::new(0., 0., 760., 440.),
    );
    // The native API requires a 32-byte key even for sandboxed HTML without RPC.
    options.secret_key = "1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31,32";
    options.callbacks.decide_navigation = Some(electrobun::allow_all_navigation);
    let view = core.create_webview(options)?;
    core.load_html_in_webview(
        view,
        &include_str!("index.html").replace("{{results}}", &report()),
    )?;
    core.show_window(id, true)
}

fn main() -> Result<(), String> {
    if std::env::args().any(|arg| arg == "--check-rays") {
        let hits = query::trace()?;
        for (i, h) in hits.iter().enumerate() {
            println!("Ray {i}: {h:?}");
            let expected = i == 1 || i == 2;
            if (h[0] != 0.) != expected || (expected && (h[1] - 2.).abs() > 1e-5) {
                return Err(format!("Unexpected intersection for ray {i}"));
            }
        }
        return Ok(());
    }
    let paths = electrobun::resolve_bundle_paths()?;
    let info = electrobun::resolve_app_info_from_bundle(&paths)?;
    let core = CORE.get_or_init(|| Core::load().expect("Electrobun core"));
    thread::spawn(move || {
        thread::sleep(Duration::from_millis(150));
        if let Err(e) = show(core, &paths) {
            eprintln!("Cannot open inspector: {e}");
            let _ = core.stop_event_loop();
        }
    });
    core.run_main_thread(&info)
}
