use std::ffi::{CStr, CString};
use std::fs;
use std::mem;
use std::os::raw::{c_char, c_int, c_void};
use std::path::PathBuf;
use std::ptr;
use std::sync::atomic::{AtomicBool, AtomicPtr, AtomicUsize, Ordering};
use std::sync::Mutex;

pub const INSTALL_ROOT_NAME_ENVIRONMENT_VARIABLE: &str = "ELECTROBUN_INSTALL_ROOT_NAME";

#[cfg(unix)]
mod dynlib {
    use super::*;

    const RTLD_NOW: c_int = 2;

    #[cfg(target_os = "linux")]
    #[link(name = "dl")]
    unsafe extern "C" {
        fn dlopen(filename: *const c_char, flag: c_int) -> *mut c_void;
        fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
        fn dlclose(handle: *mut c_void) -> c_int;
        fn dlerror() -> *const c_char;
    }

    #[cfg(not(target_os = "linux"))]
    unsafe extern "C" {
        fn dlopen(filename: *const c_char, flag: c_int) -> *mut c_void;
        fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
        fn dlclose(handle: *mut c_void) -> c_int;
        fn dlerror() -> *const c_char;
    }

    pub struct DynamicLibrary {
        handle: *mut c_void,
    }

    unsafe impl Send for DynamicLibrary {}
    unsafe impl Sync for DynamicLibrary {}

    impl DynamicLibrary {
        pub fn open(path: &PathBuf) -> Result<Self, String> {
            let path = CString::new(path.to_string_lossy().as_bytes())
                .map_err(|_| format!("invalid dynamic library path: {}", path.display()))?;
            let handle = unsafe { dlopen(path.as_ptr(), RTLD_NOW) };
            if handle.is_null() {
                return Err(last_dl_error());
            }
            Ok(Self { handle })
        }

        pub fn symbol<T: Copy>(&self, name: &str) -> Result<T, String> {
            let name_c = CString::new(name)
                .map_err(|_| format!("invalid dynamic library symbol: {name}"))?;
            let ptr = unsafe { dlsym(self.handle, name_c.as_ptr()) };
            if ptr.is_null() {
                return Err(format!("missing core symbol {name}: {}", last_dl_error()));
            }
            Ok(unsafe { std::mem::transmute_copy(&ptr) })
        }
    }

    impl Drop for DynamicLibrary {
        fn drop(&mut self) {
            if !self.handle.is_null() {
                unsafe {
                    dlclose(self.handle);
                }
            }
        }
    }

    fn last_dl_error() -> String {
        let ptr = unsafe { dlerror() };
        if ptr.is_null() {
            return "unknown dynamic loader error".to_string();
        }
        unsafe { CStr::from_ptr(ptr).to_string_lossy().into_owned() }
    }
}

#[cfg(windows)]
mod dynlib {
    use super::*;
    use std::os::windows::ffi::OsStrExt;

    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn LoadLibraryW(lp_lib_file_name: *const u16) -> *mut c_void;
        fn GetProcAddress(h_module: *mut c_void, lp_proc_name: *const c_char) -> *mut c_void;
        fn FreeLibrary(h_lib_module: *mut c_void) -> i32;
    }

    pub struct DynamicLibrary {
        handle: *mut c_void,
    }

    unsafe impl Send for DynamicLibrary {}
    unsafe impl Sync for DynamicLibrary {}

    impl DynamicLibrary {
        pub fn open(path: &PathBuf) -> Result<Self, String> {
            let mut path_w: Vec<u16> = path.as_os_str().encode_wide().collect();
            path_w.push(0);
            let handle = unsafe { LoadLibraryW(path_w.as_ptr()) };
            if handle.is_null() {
                return Err(format!(
                    "failed to load dynamic library: {}",
                    path.display()
                ));
            }
            Ok(Self { handle })
        }

        pub fn symbol<T: Copy>(&self, name: &str) -> Result<T, String> {
            let name_c = CString::new(name)
                .map_err(|_| format!("invalid dynamic library symbol: {name}"))?;
            let ptr = unsafe { GetProcAddress(self.handle, name_c.as_ptr()) };
            if ptr.is_null() {
                return Err(format!("missing core symbol {name}"));
            }
            Ok(unsafe { std::mem::transmute_copy(&ptr) })
        }
    }

    impl Drop for DynamicLibrary {
        fn drop(&mut self) {
            if !self.handle.is_null() {
                unsafe {
                    FreeLibrary(self.handle);
                }
            }
        }
    }
}

pub type WindowCloseHandler = extern "C" fn(u32);
pub type WindowShouldCloseHandler = extern "C" fn(u32);
pub type WindowMoveHandler = extern "C" fn(u32, f64, f64);
pub type WindowResizeHandler = extern "C" fn(u32, f64, f64, f64, f64);
pub type WindowFocusHandler = extern "C" fn(u32);
pub type WindowBlurHandler = extern "C" fn(u32);
pub type WindowKeyHandler = extern "C" fn(u32, u32, u32, u32, u32);
pub type DecideNavigationHandler = extern "C" fn(u32, *const c_char) -> u32;
pub type WebviewEventHandler = extern "C" fn(u32, *const c_char, *const c_char);
pub type WebviewPostMessageHandler = extern "C" fn(u32, *const c_char);
pub type StatusItemHandler = extern "C" fn(u32, *const c_char);
pub type GlobalShortcutHandler = extern "C" fn(*const c_char);
pub type QuitRequestedHandler = extern "C" fn();
/// Only schedule a drain on the application loop. This callback can run
/// synchronously during registration or on a Core producer thread. Never
/// block, unwind, stop the launcher or drop the last Core reference here.
pub type LaunchWakeHandler = extern "C" fn();

pub type URLOpenHandler = extern "C" fn(*const c_char);
pub type AppReopenHandler = extern "C" fn();

// Quit-requested plumbing.
//
// The core invokes its quit-requested handler when the last window closes (see
// `set_exit_on_last_window_closed`, on by default), when the app is asked to
// terminate (Cmd+Q), and on SIGINT/SIGTERM. The JS SDK always registers a
// handler, which is why closing the last window quits a Bun app. Rust apps used
// to leave the handler unset, so the process kept running headless after the
// last window closed. `Core::load` now installs the trampoline below so every
// Rust app gets the same default: stop the event loop, which lets
// `run_main_thread` return and `main` unwind normally.
static QUIT_REQUESTED_STOP_EVENT_LOOP: AtomicPtr<c_void> = AtomicPtr::new(ptr::null_mut());
static QUIT_REQUESTED_USER_HANDLER: AtomicPtr<c_void> = AtomicPtr::new(ptr::null_mut());

extern "C" fn quit_requested_trampoline() {
    let user = QUIT_REQUESTED_USER_HANDLER.load(Ordering::Acquire);
    if !user.is_null() {
        let handler: QuitRequestedHandler = unsafe { mem::transmute(user) };
        handler();
        return;
    }
    let stop = QUIT_REQUESTED_STOP_EVENT_LOOP.load(Ordering::Acquire);
    if !stop.is_null() {
        let stop_event_loop: StopEventLoopFn = unsafe { mem::transmute(stop) };
        unsafe { stop_event_loop() };
    }
}

#[derive(Clone, Copy)]
pub enum Renderer {
    Native,
    Cef,
}

impl Renderer {
    fn as_str(self) -> &'static str {
        match self {
            Renderer::Native => "native",
            Renderer::Cef => "cef",
        }
    }
}

#[derive(Clone)]
pub struct AppInfo {
    pub identifier: String,
    pub name: String,
    pub channel: String,
}

impl AppInfo {
    /// Returns true only for the canonical stable and canary release channels.
    pub fn is_packaged(&self) -> bool {
        matches!(self.channel.as_str(), "stable" | "canary")
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InstanceRole {
    /// This process owns the profile until Core shutdown.
    Primary,
    /// The existing process accepted this launch. The caller decides when to exit.
    Forwarded,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DesktopError {
    Unavailable,
    Denied,
    Cancelled,
    Failed,
    InvalidArgument,
    InvalidHandle,
    BufferTooSmall(usize),
    WouldBlock,
    Closed,
    InvalidResponse,
    UnknownStatus(u32),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LoginItemState {
    Disabled,
    Enabled,
    RequiresApproval,
    NotFound,
}

impl LoginItemState {
    fn decode(value: u32) -> Result<Self, DesktopError> {
        match value {
            0 => Ok(Self::Disabled),
            1 => Ok(Self::Enabled),
            2 => Ok(Self::RequiresApproval),
            3 => Ok(Self::NotFound),
            _ => Err(DesktopError::InvalidResponse),
        }
    }
}

/// Setting a login item can be denied pending explicit OS approval.
/// Other failures carry no reliable state.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LoginItemError {
    pub status: DesktopError,
    pub state: Option<LoginItemState>,
}

impl From<DesktopError> for LoginItemError {
    fn from(status: DesktopError) -> Self {
        Self {
            status,
            state: None,
        }
    }
}

impl std::fmt::Display for LoginItemError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "login item update failed ({:?}, {:?})",
            self.status, self.state
        )
    }
}

impl std::error::Error for LoginItemError {}

/// Launch operations use the same status codes as the other desktop APIs.
pub use DesktopError as LaunchError;

impl std::fmt::Display for DesktopError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(formatter, "desktop operation failed ({self:?})")
    }
}

impl std::error::Error for DesktopError {}

fn desktop_status(status: u32, required: u32) -> Result<(), DesktopError> {
    use DesktopError::*;
    Err(match status {
        0 => return Ok(()),
        1 => Unavailable,
        2 => Denied,
        3 => Cancelled,
        4 => Failed,
        5 => InvalidArgument,
        6 => InvalidHandle,
        7 => BufferTooSmall(required as usize),
        8 => WouldBlock,
        9 => Closed,
        other => UnknownStatus(other),
    })
}

type SetLaunchWakeFn = unsafe extern "C" fn(Option<LaunchWakeHandler>) -> u32;
type ReleaseInstanceFn = unsafe extern "C" fn() -> u32;

#[derive(Default)]
struct LaunchState {
    unregister: Option<SetLaunchWakeFn>,
    release: Option<ReleaseInstanceFn>,
}

fn instance_request(
    app: &AppInfo,
    profile: Option<&str>,
    argv: &[&str],
    cwd: Option<&str>,
) -> Result<String, LaunchError> {
    let fields = [
        app.identifier.as_str(),
        app.channel.as_str(),
        profile.unwrap_or_default(),
    ];
    if app.identifier.is_empty()
        || fields.iter().any(|s| s.len() > 4096 || s.contains('\0'))
        || argv.len() > 4096
    {
        return Err(LaunchError::InvalidArgument);
    }
    let mut remaining: usize = 256 * 1024;
    for text in argv.iter().copied().chain(cwd) {
        if text.len() > remaining || text.contains('\0') {
            return Err(LaunchError::InvalidArgument);
        }
        remaining -= text.len();
    }
    let mut json = format!(
        r#"{{"identifier":{},"channel":{}"#,
        json_string_literal(&app.identifier),
        json_string_literal(&app.channel)
    );
    if let Some(profile) = profile {
        json.push_str(r#","profile":"#);
        json.push_str(&json_string_literal(profile));
    }
    json.push_str(r#","argv":["#);
    for (i, arg) in argv.iter().enumerate() {
        if i != 0 {
            json.push(',');
        }
        json.push_str(&json_string_literal(arg));
    }
    json.push(']');
    if let Some(cwd) = cwd {
        json.push_str(r#","cwd":"#);
        json.push_str(&json_string_literal(cwd));
    }
    json.push('}');
    if json.len() > (1 << 20) {
        return Err(LaunchError::InvalidArgument);
    }
    Ok(json)
}

#[derive(Clone, Copy)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl Rect {
    pub fn new(x: f64, y: f64, width: f64, height: f64) -> Self {
        Self {
            x,
            y,
            width,
            height,
        }
    }
}

impl Default for Rect {
    fn default() -> Self {
        Self {
            x: 0.0,
            y: 0.0,
            width: 800.0,
            height: 600.0,
        }
    }
}

#[derive(Default)]
pub struct WindowStyle {
    pub borderless: bool,
    pub titled: bool,
    pub closable: bool,
    pub miniaturizable: bool,
    pub resizable: bool,
    pub unified_title_and_toolbar: bool,
    pub full_screen: bool,
    pub full_size_content_view: bool,
    pub utility_window: bool,
    pub doc_modal_window: bool,
    pub nonactivating_panel: bool,
    pub hud_window: bool,
}

impl WindowStyle {
    pub fn standard() -> Self {
        Self {
            borderless: false,
            titled: true,
            closable: true,
            miniaturizable: true,
            resizable: true,
            unified_title_and_toolbar: false,
            full_screen: false,
            full_size_content_view: false,
            utility_window: false,
            doc_modal_window: false,
            nonactivating_panel: false,
            hud_window: false,
        }
    }
}

#[derive(Default)]
pub struct WindowCallbacks {
    pub close: Option<WindowCloseHandler>,
    pub should_close: Option<WindowShouldCloseHandler>,
    pub move_handler: Option<WindowMoveHandler>,
    pub resize: Option<WindowResizeHandler>,
    pub focus: Option<WindowFocusHandler>,
    pub blur: Option<WindowBlurHandler>,
    pub key: Option<WindowKeyHandler>,
}

#[derive(Default)]
pub struct TrafficLightOffset {
    pub x: f64,
    pub y: f64,
}

pub struct WindowOptions<'a> {
    pub title: &'a str,
    pub frame: Rect,
    pub style: WindowStyle,
    pub title_bar_style: &'a str,
    pub transparent: bool,
    pub hidden: bool,
    pub activate: bool,
    pub centered: bool,
    pub traffic_light_offset: TrafficLightOffset,
    pub callbacks: WindowCallbacks,
}

impl<'a> WindowOptions<'a> {
    pub fn new(title: &'a str, frame: Rect) -> Self {
        Self {
            title,
            frame,
            style: WindowStyle::standard(),
            title_bar_style: "default",
            transparent: false,
            hidden: false,
            activate: true,
            centered: false,
            traffic_light_offset: TrafficLightOffset::default(),
            callbacks: WindowCallbacks::default(),
        }
    }
}

/// Permanent dispatcher on the event producer's thread. Only enqueue the
/// webview ID. Never block, unwind, or drop the final Core reference here.
pub type WebviewLifecycleWakeHandler = extern "C" fn(u32);
type SetLifecycleWakeFn = unsafe extern "C" fn(Option<WebviewLifecycleWakeHandler>) -> u32;
type ReadWebviewJsonFn = unsafe extern "C" fn(u32, *mut u8, u32, *mut u32) -> u32;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WebviewLifecyclePhase {
    Started,
    Redirected,
    Committed,
    Finished,
    Failed,
    Blocked,
    /// Remove the view and recreate it with a fresh ID.
    RendererGone,
    Cancelled,
    Destroyed,
}

/// Authoritative native main-document event, independent of page messages.
/// A gap in a view's sequence means older events were dropped.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WebviewLifecycleEvent {
    pub webview_id: u32,
    pub sequence: u64,
    pub navigation_id: u64,
    pub document_epoch: u64,
    pub phase: WebviewLifecyclePhase,
    pub url: String,
    /// HTTP status on finish or native failure code when available, otherwise zero.
    pub code: i32,
    pub reason: String,
}

impl WebviewLifecycleEvent {
    fn decode(view_id: u32, bytes: &[u8]) -> Result<Self, DesktopError> {
        use DesktopError::InvalidResponse;
        use WebviewLifecyclePhase::*;
        let json = std::str::from_utf8(bytes).map_err(|_| InvalidResponse)?;
        let fields = insights_json_object_fields(json).ok_or(InvalidResponse)?;
        let get = |key: &str| {
            fields
                .iter()
                .find_map(|(name, value)| (name == key).then_some(*value))
                .ok_or(InvalidResponse)
        };
        let string = |key| insights_decode_string(get(key)?).ok_or(InvalidResponse);
        let webview_id = get("webviewId")?
            .parse::<u32>()
            .map_err(|_| InvalidResponse)?;
        let sequence = get("sequence")?
            .parse::<u64>()
            .map_err(|_| InvalidResponse)?;
        let phase = match string("phase")?.as_str() {
            "started" => Started,
            "redirected" => Redirected,
            "committed" => Committed,
            "finished" => Finished,
            "failed" => Failed,
            "blocked" => Blocked,
            "renderer-gone" => RendererGone,
            "cancelled" => Cancelled,
            "destroyed" => Destroyed,
            _ => return Err(InvalidResponse),
        };
        let navigation_id = get("navigationId")?.parse().map_err(|_| InvalidResponse)?;
        if webview_id == 0
            || webview_id != view_id
            || sequence == 0
            || (navigation_id == 0) != matches!(phase, RendererGone | Destroyed)
        {
            return Err(InvalidResponse);
        }
        Ok(Self {
            webview_id,
            sequence,
            navigation_id,
            document_epoch: get("documentEpoch")?.parse().map_err(|_| InvalidResponse)?,
            phase,
            url: string("url")?,
            code: get("code")?.parse().map_err(|_| InvalidResponse)?,
            reason: string("reason")?,
        })
    }
}

/// Latest native main-document activity, independent of the event backlog.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WebviewLifecycleState {
    pub webview_id: u32,
    pub sequence: u64,
    /// Zero when there is no active navigation.
    pub navigation_id: u64,
    pub document_epoch: u64,
    pub loading: bool,
    pub renderer_gone: bool,
    /// Last observed commit, possibly before the active navigation. Excludes
    /// same-document changes and can be empty if no URL was observed.
    pub committed_url: String,
}

impl WebviewLifecycleState {
    fn decode(view_id: u32, bytes: &[u8]) -> Result<Self, DesktopError> {
        use DesktopError::InvalidResponse;
        let json = std::str::from_utf8(bytes).map_err(|_| InvalidResponse)?;
        let fields = insights_json_object_fields(json).ok_or(InvalidResponse)?;
        let get = |key: &str| {
            fields
                .iter()
                .find_map(|(name, value)| (name == key).then_some(*value))
                .ok_or(InvalidResponse)
        };
        let state = Self {
            webview_id: get("webviewId")?.parse().map_err(|_| InvalidResponse)?,
            sequence: get("sequence")?.parse().map_err(|_| InvalidResponse)?,
            navigation_id: get("navigationId")?.parse().map_err(|_| InvalidResponse)?,
            document_epoch: get("documentEpoch")?.parse().map_err(|_| InvalidResponse)?,
            loading: get("loading")?.parse().map_err(|_| InvalidResponse)?,
            renderer_gone: get("rendererGone")?.parse().map_err(|_| InvalidResponse)?,
            committed_url: insights_decode_string(get("committedURL")?).ok_or(InvalidResponse)?,
        };
        if state.webview_id == 0
            || state.webview_id != view_id
            || state.sequence == 0
            || state.loading != (state.navigation_id != 0)
            || (state.loading && state.renderer_gone)
        {
            return Err(InvalidResponse);
        }
        Ok(state)
    }
}

fn read_webview_json<T>(
    read: ReadWebviewJsonFn,
    webview_id: u32,
    limit: usize,
    decode: impl FnOnce(&[u8]) -> Result<T, DesktopError>,
) -> Result<T, DesktopError> {
    use DesktopError::*;
    // No heap allocation for an empty drain. If the queue overflows,
    // the next entry can grow between calls, so retry once at the cap.
    let mut small = [0u8; 2048];
    let mut large;
    let mut buf: &mut [u8] = &mut small;
    loop {
        let mut len = 0;
        let status = unsafe { read(webview_id, buf.as_mut_ptr(), buf.len() as u32, &mut len) };
        match desktop_status(status, len) {
            Err(BufferTooSmall(n)) if n > buf.len() && n <= limit => {
                large = vec![0; limit];
                buf = &mut large;
            }
            Ok(()) if len > 0 && len as usize <= buf.len() => {
                return decode(&buf[..len as usize]);
            }
            Ok(()) | Err(BufferTooSmall(_)) => return Err(InvalidResponse),
            Err(error) => return Err(error),
        }
    }
}

/// Permanent dispatcher. Only schedule a drain by view ID, even when called
/// inline. Never block, unwind, remove the view or access UI from this callback.
pub type WebviewRequestWakeHandler = extern "C" fn(u32);
type ReplyWebviewRequestFn = unsafe extern "C" fn(u32, u64, bool, *const c_char) -> u32;
const MAX_SAFE_JSON_ID: u64 = (1 << 53) - 1;

/// Allow the verified document to request normal browser/OS consent.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WebviewGrant {
    Camera,
    Microphone,
    Geolocation,
}

/// Exact native main-frame policy. Core validates the canonical lowercase
/// HTTPS or views:// origin, method names and unique grants before installation.
pub struct WebviewPolicy<'a> {
    pub origin: &'a str,
    pub methods: &'a [&'a str],
    pub grants: &'a [WebviewGrant],
}

impl WebviewPolicy<'_> {
    fn encode(&self) -> Result<CString, DesktopError> {
        use DesktopError::InvalidArgument;
        if self.origin.len() > 280
            || self.origin.contains('\0')
            || self.methods.len() > 64
            || self.grants.len() > 3
            || (self.methods.is_empty() && self.grants.is_empty())
        {
            return Err(InvalidArgument);
        }
        let mut json = format!(
            r#"{{"origin":{},"methods":["#,
            json_string_literal(self.origin)
        );
        for (i, name) in self.methods.iter().enumerate() {
            if !(1..=64).contains(&name.len())
                || !name
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'-' | b'.'))
            {
                return Err(InvalidArgument);
            }
            if i > 0 {
                json.push(',');
            }
            json.push_str(&json_string_literal(name));
        }
        json.push_str(r#"],"grants":["#);
        for (i, grant) in self.grants.iter().enumerate() {
            if i > 0 {
                json.push(',');
            }
            json.push_str(match grant {
                WebviewGrant::Camera => r#""camera""#,
                WebviewGrant::Microphone => r#""microphone""#,
                WebviewGrant::Geolocation => r#""geolocation""#,
            });
        }
        json.push_str("]}");
        CString::new(json).map_err(|_| InvalidArgument)
    }
}

/// An authenticated request envelope. The params remain untrusted: validate
/// their schema and application-level authorization before taking any action.
#[derive(Debug, PartialEq, Eq)]
pub struct WebviewRequest {
    pub webview_id: u32,
    pub request_id: u64,
    /// Independent of the lifecycle event counter.
    pub document_epoch: u64,
    pub origin: String,
    pub method: String,
    pub params_json: String,
}

impl WebviewRequest {
    fn decode(id: u32, policy: &WebviewPolicy<'_>, bytes: &[u8]) -> Result<Self, DesktopError> {
        use DesktopError::InvalidResponse;
        let json = std::str::from_utf8(bytes).map_err(|_| InvalidResponse)?;
        // The request envelope adds one level around up to 64 levels of params.
        let fields = json_object_fields_with_depth(json, 65).ok_or(InvalidResponse)?;
        let get = |key: &str| {
            fields
                .iter()
                .find_map(|(name, value)| (name == key).then_some(*value))
                .ok_or(InvalidResponse)
        };
        let view = get("webviewId")?
            .parse::<u32>()
            .map_err(|_| InvalidResponse)?;
        let request_id = get("requestId")?.parse().map_err(|_| InvalidResponse)?;
        let document_epoch = get("documentEpoch")?.parse().map_err(|_| InvalidResponse)?;
        let origin = insights_decode_string(get("origin")?).ok_or(InvalidResponse)?;
        let method = insights_decode_string(get("method")?).ok_or(InvalidResponse)?;
        let params = get("params")?;
        if view != id
            || !(1..=MAX_SAFE_JSON_ID).contains(&request_id)
            || !(1..=MAX_SAFE_JSON_ID).contains(&document_epoch)
            || origin != policy.origin
            || !policy.methods.contains(&method.as_str())
            || params.len() > 32768
        {
            return Err(InvalidResponse);
        }
        Ok(Self {
            webview_id: id,
            request_id,
            document_epoch,
            origin,
            method,
            params_json: params.to_owned(),
        })
    }
}

/// Dropping this handle removes the view and detaches its dispatcher.
/// Keep it alive while the view is in use and recreate it on renderer loss.
#[must_use = "dropping this handle removes the policy WebView"]
pub struct PolicyWebview<'a> {
    view: GuardedWebview<'a>,
    policy: WebviewPolicy<'a>,
    read: ReadWebviewJsonFn,
    reply: ReplyWebviewRequestFn,
}

impl Core {
    /// Create an empty sandboxed view, install the strict native policy, then
    /// load options.url. Supply the existing comma-separated 32-byte secret
    /// required by the creation ABI. No legacy preload or message callbacks.
    /// Unsupported backends return Unavailable without any bridge fallback.
    pub fn create_policy_webview<'a>(
        &'a self,
        options: WebviewOptions<'_>,
        policy: WebviewPolicy<'a>,
        wake: Option<WebviewRequestWakeHandler>,
    ) -> Result<PolicyWebview<'a>, DesktopError> {
        use DesktopError::*;
        validate_guarded_options(&options)?;
        if !policy.methods.is_empty() && wake.is_none() {
            return Err(InvalidArgument);
        }
        let json = policy.encode()?;
        let configure: unsafe extern "C" fn(
            u32,
            *const c_char,
            Option<WebviewRequestWakeHandler>,
        ) -> u32 = self.desktop_symbol("electrobunConfigureWebviewPolicy")?;
        let read = self.desktop_symbol("electrobunReadWebviewRequest")?;
        let reply = self.desktop_symbol("electrobunReplyWebviewRequest")?;
        let view = self.open_guarded_webview(options, |id| {
            desktop_status(unsafe { configure(id, json.as_ptr(), wake) }, 0)
        })?;
        Ok(PolicyWebview {
            view,
            policy,
            read,
            reply,
        })
    }
}

impl PolicyWebview<'_> {
    pub fn id(&self) -> u32 {
        self.view.id
    }

    /// Use one reader. Drain after creation and each wake until WouldBlock.
    pub fn read_request(&self) -> Result<WebviewRequest, DesktopError> {
        read_webview_json(self.read, self.view.id, 65536, |bytes| {
            WebviewRequest::decode(self.view.id, &self.policy, bytes)
        })
    }

    /// Reply once with one complete JSON value. Navigation or destruction
    /// invalidates outstanding IDs. Never retry through a legacy transport.
    pub fn reply(
        &self,
        request_id: u64,
        success: bool,
        result_json: &str,
    ) -> Result<(), DesktopError> {
        if !(1..=MAX_SAFE_JSON_ID).contains(&request_id) || result_json.len() > 32768 {
            return Err(DesktopError::InvalidArgument);
        }
        let start = insights_skip_space(result_json, 0);
        let end =
            insights_json_value_end(result_json, start, 64).ok_or(DesktopError::InvalidArgument)?;
        if insights_skip_space(result_json, end) != result_json.len() {
            return Err(DesktopError::InvalidArgument);
        }
        let result = CString::new(result_json).map_err(|_| DesktopError::InvalidArgument)?;
        desktop_status(
            unsafe { (self.reply)(self.view.id, request_id, success, result.as_ptr()) },
            0,
        )
    }
}

fn validate_guarded_options(options: &WebviewOptions<'_>) -> Result<(), DesktopError> {
    let callbacks = &options.callbacks;
    if !options.sandbox
        || !options.preload.is_empty()
        || options.allowed_protocols.app_data
        || options.host_webview_id != 0
        || options.url.is_empty()
        || options.url.contains('\0')
        || options.secret_key.is_empty()
        || callbacks.event.is_some()
        || callbacks.event_bridge.is_some()
        || callbacks.host_bridge.is_some()
        || callbacks.bun_bridge.is_some()
        || callbacks.internal_bridge.is_some()
    {
        return Err(DesktopError::InvalidArgument);
    }
    Ok(())
}

struct GuardedWebview<'a> {
    core: &'a Core,
    id: u32,
}

impl Core {
    fn open_guarded_webview(
        &self,
        mut options: WebviewOptions<'_>,
        install: impl FnOnce(u32) -> Result<(), DesktopError>,
    ) -> Result<GuardedWebview<'_>, DesktopError> {
        let target = mem::replace(&mut options.url, "");
        let id = self
            .create_webview(options)
            .map_err(|_| DesktopError::Failed)?;
        let view = GuardedWebview { core: self, id };
        install(id)?;
        self.load_url_in_webview(id, target)
            .map_err(|_| DesktopError::Failed)?;
        Ok(view)
    }
}

impl Drop for GuardedWebview<'_> {
    fn drop(&mut self) {
        let _ = self.core.remove_webview(self.id);
    }
}

/// Permanent producer-thread dispatcher. Only enqueue the WebView ID.
/// Never block, unwind, or access a view directly in this callback.
pub type WebviewResourceWakeHandler = extern "C" fn(u32);

#[derive(Debug, PartialEq, Eq)]
pub enum WebviewResourceEvent {
    /// Decoded relative resource name, never a filesystem authorization.
    Request {
        request_id: u64,
        path: String,
        range: String,
    },
    Writable {
        request_id: u64,
    },
    Cancelled {
        request_id: u64,
    },
}

impl WebviewResourceEvent {
    fn decode(bytes: &[u8]) -> Result<Self, DesktopError> {
        use DesktopError::InvalidResponse;
        let source = std::str::from_utf8(bytes).map_err(|_| InvalidResponse)?;
        let fields = insights_json_object_fields(source).ok_or(InvalidResponse)?;
        let field = |key: &str| {
            fields
                .iter()
                .find_map(|(name, v)| (name == key).then_some(*v))
                .ok_or(InvalidResponse)
        };
        let string = |key| insights_decode_string(field(key)?).ok_or(InvalidResponse);
        let request_id = field("requestId")?
            .parse::<u64>()
            .map_err(|_| InvalidResponse)?;
        if !(1..=MAX_SAFE_JSON_ID).contains(&request_id) {
            return Err(InvalidResponse);
        }
        match string("kind")?.as_str() {
            "request" => {
                let path = string("path")?;
                if path.len() > 4096
                    || path.contains(['\0', '\\'])
                    || path.split('/').any(|s| matches!(s, "" | "." | ".."))
                {
                    return Err(InvalidResponse);
                }
                let range = string("range")?;
                if range.len() > 64 || !range.is_ascii() || range.contains('\0') {
                    return Err(InvalidResponse);
                }
                Ok(Self::Request {
                    request_id,
                    path,
                    range,
                })
            }
            "writable" => Ok(Self::Writable { request_id }),
            "cancelled" => Ok(Self::Cancelled { request_id }),
            _ => Err(InvalidResponse),
        }
    }
}

/// Host-owned streams for one verified local document origin. Dropping this
/// handle removes the view, releases pending work and detaches the callback.
#[must_use = "dropping the handle removes the resource WebView"]
pub struct ResourceWebview<'a> {
    view: GuardedWebview<'a>,
    read: ReadWebviewJsonFn,
    begin: unsafe extern "C" fn(u32, u64, u32, *const c_char, u64, *mut u64, *mut u64) -> u32,
    write: unsafe extern "C" fn(u32, u64, *const u8, u32) -> u32,
    cancel: unsafe extern "C" fn(u32, u64) -> u32,
}

impl Core {
    /// Install a trusted host route at `views://host/__electrobun_resource/`
    /// before loading a bundled document from the same exact origin. Provide
    /// the standard 32-byte secret in options. Only the first committed local
    /// document can serve requests. After a reload or renderer loss recreate
    /// the view. No guest bridge or fallback on unsupported engines.
    pub fn create_resource_webview(
        &self,
        options: WebviewOptions<'_>,
        origin: &str,
        wake: WebviewResourceWakeHandler,
    ) -> Result<ResourceWebview<'_>, DesktopError> {
        validate_guarded_options(&options)?;
        let host = origin
            .strip_prefix("views://")
            .ok_or(DesktopError::InvalidArgument)?;
        if !options.allowed_protocols.views
            || !valid_host_labels(host)
            || !options
                .url
                .strip_prefix(origin)
                .is_some_and(|rest| rest.starts_with('/') && !reserved_resource_route(rest))
        {
            return Err(DesktopError::InvalidArgument);
        }
        let origin = CString::new(origin).map_err(|_| DesktopError::InvalidArgument)?;
        let install: unsafe extern "C" fn(u32, *const c_char, WebviewResourceWakeHandler) -> u32 =
            self.desktop_symbol("electrobunInstallWebviewResources")?;
        let read = self.desktop_symbol("electrobunReadWebviewResourceEvent")?;
        let begin = self.desktop_symbol("electrobunBeginWebviewResourceResponse")?;
        let write = self.desktop_symbol("electrobunWriteWebviewResource")?;
        let cancel = self.desktop_symbol("electrobunCancelWebviewResource")?;
        let view = self.open_guarded_webview(options, |id| {
            desktop_status(unsafe { install(id, origin.as_ptr(), wake) }, 0)
        })?;
        Ok(ResourceWebview {
            view,
            read,
            begin,
            write,
            cancel,
        })
    }
}

impl ResourceWebview<'_> {
    pub fn id(&self) -> u32 {
        self.view.id
    }

    /// Drain after creation and on every wake until WouldBlock.
    pub fn read_event(&self) -> Result<WebviewResourceEvent, DesktopError> {
        read_webview_json(self.read, self.id(), 32768, WebviewResourceEvent::decode)
    }

    /// Begin once. Core interprets the range and returns exactly the byte
    /// interval to send. An empty interval is complete without writing.
    pub fn begin_response(
        &self,
        request_id: u64,
        status: u32,
        mime: &str,
        total: u64,
    ) -> Result<std::ops::Range<u64>, DesktopError> {
        if !(1..=MAX_SAFE_JSON_ID).contains(&request_id)
            || total > MAX_SAFE_JSON_ID
            || !matches!(status,200|400..=415|417..=599)
            || mime.len() > 127
            || !mime
                .split_once('/')
                .is_some_and(|(a, b)| !a.is_empty() && !b.is_empty() && !b.contains('/'))
            || !mime.bytes().all(|b| b.is_ascii_graphic() && b != b';')
        {
            return Err(DesktopError::InvalidArgument);
        }
        let mime = CString::new(mime).map_err(|_| DesktopError::InvalidArgument)?;
        let (mut offset, mut len) = (u64::MAX, u64::MAX);
        desktop_status(
            unsafe {
                (self.begin)(
                    self.id(),
                    request_id,
                    status,
                    mime.as_ptr(),
                    total,
                    &mut offset,
                    &mut len,
                )
            },
            0,
        )?;
        if offset > total || len > total - offset {
            let _ = self.cancel(request_id);
            return Err(DesktopError::InvalidResponse);
        }
        Ok(offset..offset + len)
    }

    /// Write a whole chunk. On WouldBlock retain the same bytes and retry
    /// only after Writable. Cancel the request if the source fails.
    pub fn write(&self, request_id: u64, bytes: &[u8]) -> Result<(), DesktopError> {
        if !(1..=MAX_SAFE_JSON_ID).contains(&request_id) || !(1..=65536).contains(&bytes.len()) {
            return Err(DesktopError::InvalidArgument);
        }
        desktop_status(
            unsafe { (self.write)(self.id(), request_id, bytes.as_ptr(), bytes.len() as u32) },
            0,
        )
    }

    pub fn cancel(&self, request_id: u64) -> Result<(), DesktopError> {
        if !(1..=MAX_SAFE_JSON_ID).contains(&request_id) {
            return Err(DesktopError::InvalidArgument);
        }
        desktop_status(unsafe { (self.cancel)(self.id(), request_id) }, 0)
    }
}

// Match CefWebviewResources::reserved for the initial navigation only.
// The browser lets ".." pop an empty segment in "a//..". Only leading
// empties can be ignored because CEF compares the first nonempty segment.
fn reserved_resource_route(path: &str) -> bool {
    const ROUTE: &[u8] = b"__electrobun_resource";
    if path.starts_with("/__electrobun_resource/") {
        return true;
    }
    let path = path.split(['?', '#']).next().unwrap_or_default();
    let mut decoded = Vec::new();
    let mut depth = 0usize;
    let mut reserved = false;
    for raw in path.split(['/', '\\']) {
        let mut part = raw.as_bytes();
        if raw.contains('%') {
            decoded.clear();
            let mut chunks = raw.split('%');
            decoded.extend_from_slice(chunks.next().unwrap_or_default().as_bytes());
            for chunk in chunks {
                let Some(hex) = chunk.get(..2) else {
                    return false;
                };
                let Ok(byte) = u8::from_str_radix(hex, 16) else {
                    return false;
                };
                decoded.push(byte);
                decoded.extend_from_slice(&chunk.as_bytes()[2..]);
            }
            part = &decoded;
        }
        match part {
            b"" if depth == 0 => continue,
            b"." => continue,
            b".." => depth = depth.saturating_sub(1),
            _ => {
                if depth == 0 {
                    reserved = if cfg!(any(windows, target_os = "macos")) {
                        while matches!(part.last(), Some(b' ' | b'.')) {
                            part = &part[..part.len() - 1];
                        }
                        part.eq_ignore_ascii_case(ROUTE)
                    } else {
                        part == ROUTE
                    };
                }
                depth += 1;
            }
        }
    }
    depth != 0 && reserved
}

fn valid_host_labels(host: &str) -> bool {
    host.len() <= 253
        && host.split('.').all(|part| {
            (1..=63).contains(&part.len())
                && !part.starts_with('-')
                && !part.ends_with('-')
                && part
                    .bytes()
                    .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
        })
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NetworkMethod {
    Get,
    Head,
    Post,
    Put,
    Patch,
    Delete,
    Options,
}

impl NetworkMethod {
    fn as_str(self) -> &'static str {
        match self {
            Self::Get => "GET",
            Self::Head => "HEAD",
            Self::Post => "POST",
            Self::Put => "PUT",
            Self::Patch => "PATCH",
            Self::Delete => "DELETE",
            Self::Options => "OPTIONS",
        }
    }
}

#[derive(Clone, Copy)]
pub enum NetworkAction<'a> {
    Observe,
    Block,
    /// Replace X-Electrobun-Client with a non-secret tag over HTTPS only.
    SetClient(&'a str),
    /// Replace X-Electrobun-Channel with a non-secret tag over HTTPS only.
    SetChannel(&'a str),
}

#[derive(Clone, Copy)]
pub struct NetworkRule<'a> {
    /// Exact lowercase HTTP(S) origin, without credentials, path or default port.
    pub origin: &'a str,
    /// None matches all methods.
    pub method: Option<NetworkMethod>,
    pub action: NetworkAction<'a>,
}

#[derive(Default)]
pub struct SessionNetwork<'a> {
    /// Explicit http://host:port only. Platform-mandated bypasses may apply.
    pub proxy: Option<&'a str>,
    /// First match wins. No cookies, query data or request headers are observed.
    pub rules: &'a [NetworkRule<'a>],
}

fn network_partition(partition: &str) -> Result<CString, DesktopError> {
    let name = partition.strip_prefix("persist:").unwrap_or(partition);
    if !(1..=48).contains(&name.len())
        || matches!(name, "default" | "system" | "private")
        || !name.as_bytes()[0].is_ascii_lowercase()
        || !name
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'-' | b'_'))
    {
        return Err(DesktopError::InvalidArgument);
    }
    CString::new(partition).map_err(|_| DesktopError::InvalidArgument)
}

// Bound the request before serialization. Core owns final canonicalization,
// platform support checks and the immutable partition reservation.
fn network_url(url: &str, proxy: bool) -> bool {
    let (authority, default_port) = if let Some(host) = url.strip_prefix("http://") {
        (host, 80)
    } else if let Some(host) = url.strip_prefix("https://").filter(|_| !proxy) {
        (host, 443)
    } else {
        return false;
    };
    let (host, port) = match authority.split_once(':') {
        Some((host, port)) => (host, Some(port)),
        None => (authority, None),
    };
    if !valid_host_labels(host) {
        return false;
    }
    match port {
        None => !proxy,
        Some(port) => {
            !port.starts_with('0')
                && port.bytes().all(|b| b.is_ascii_digit())
                && port
                    .parse::<u16>()
                    .is_ok_and(|p| proxy || p != default_port)
        }
    }
}

impl SessionNetwork<'_> {
    fn encode(&self) -> Result<CString, DesktopError> {
        use DesktopError::InvalidArgument;
        use NetworkAction::*;
        if self.rules.len() > 64 || (self.proxy.is_none() && self.rules.is_empty()) {
            return Err(InvalidArgument);
        }
        let mut json = String::from("{");
        if let Some(proxy) = self.proxy {
            if !network_url(proxy, true) {
                return Err(InvalidArgument);
            }
            json.push_str(r#""proxy":"#);
            json.push_str(&json_string_literal(proxy));
            if !self.rules.is_empty() {
                json.push(',');
            }
        }
        if !self.rules.is_empty() {
            json.push_str(r#""rules":["#);
            for (index, rule) in self.rules.iter().enumerate() {
                if !network_url(rule.origin, false) {
                    return Err(InvalidArgument);
                }
                if index != 0 {
                    json.push(',');
                }
                json.push_str(r#"{"origin":"#);
                json.push_str(&json_string_literal(rule.origin));
                if let Some(method) = rule.method {
                    json.push_str(r#","method":"#);
                    json.push_str(&json_string_literal(method.as_str()));
                }
                match rule.action {
                    Observe => json.push_str(r#","action":"observe""#),
                    Block => json.push_str(r#","action":"block""#),
                    SetClient(value) | SetChannel(value) => {
                        if !rule.origin.starts_with("https://")
                            || !(1..=64).contains(&value.len())
                            || !value.bytes().all(|c| {
                                c.is_ascii_alphanumeric() || matches!(c, b'_' | b'.' | b'-')
                            })
                        {
                            return Err(InvalidArgument);
                        }
                        let name = if matches!(rule.action, SetClient(_)) {
                            "X-Electrobun-Client"
                        } else {
                            "X-Electrobun-Channel"
                        };
                        json.push_str(r#","action":"setHeader","name":"#);
                        json.push_str(&json_string_literal(name));
                        json.push_str(r#","value":"#);
                        json.push_str(&json_string_literal(value));
                    }
                }
                json.push('}');
            }
            json.push(']');
        }
        json.push('}');
        if json.len() > 32768 {
            return Err(InvalidArgument);
        }
        CString::new(json).map_err(|_| InvalidArgument)
    }
}

fn network_matches(bytes: &[u8]) -> Option<Vec<Option<u64>>> {
    let json = std::str::from_utf8(bytes).ok()?;
    let entries = insights_json_field(json, "matches")?
        .strip_prefix('[')?
        .strip_suffix(']')?
        .trim();
    let mut counts = Vec::new();
    if !entries.is_empty() {
        for entry in entries.split(',') {
            if counts.len() == 64 {
                return None;
            }
            counts.push(match entry.trim() {
                "null" => None,
                value => Some(
                    value
                        .parse::<u64>()
                        .ok()
                        .filter(|n| *n <= MAX_SAFE_JSON_ID)?,
                ),
            });
        }
    }
    Some(counts)
}

type ReadNetworkFn = unsafe extern "C" fn(*const c_char, *mut u8, u32, *mut u32) -> u32;

impl Core {
    /// Configure a named native profile once before its first session or
    /// WebView use. A successful policy lasts until process exit. Never
    /// proceed with an unconfigured profile when installation fails.
    pub fn configure_session_network(
        &self,
        partition: &str,
        options: SessionNetwork<'_>,
    ) -> Result<(), DesktopError> {
        let partition = network_partition(partition)?;
        let json = options.encode()?;
        let set: unsafe extern "C" fn(*const c_char, *const c_char) -> u32 =
            self.desktop_symbol("electrobunConfigureSessionNetwork")?;
        let _: ReadNetworkFn = self.desktop_symbol("electrobunReadSessionNetwork")?;
        desktop_status(unsafe { set(partition.as_ptr(), json.as_ptr()) }, 0)
    }

    /// Cumulative counts in rule order. None means the engine cannot report
    /// this rule's count. Reading never exposes individual requests.
    pub fn read_session_network(&self, partition: &str) -> Result<Vec<Option<u64>>, DesktopError> {
        let partition = network_partition(partition)?;
        let read: ReadNetworkFn = self.desktop_symbol("electrobunReadSessionNetwork")?;
        let mut bytes = [0u8; 2048];
        let mut len = 0;
        let status = unsafe {
            read(
                partition.as_ptr(),
                bytes.as_mut_ptr(),
                bytes.len() as u32,
                &mut len,
            )
        };
        match desktop_status(status, len) {
            Ok(()) => bytes
                .get(..len as usize)
                .and_then(network_matches)
                .ok_or(DesktopError::InvalidResponse),
            Err(DesktopError::BufferTooSmall(_)) => Err(DesktopError::InvalidResponse),
            Err(error) => Err(error),
        }
    }
}

#[derive(Default)]
pub struct WebviewCallbacks {
    pub decide_navigation: Option<DecideNavigationHandler>,
    pub event: Option<WebviewEventHandler>,
    pub event_bridge: Option<WebviewPostMessageHandler>,
    pub host_bridge: Option<WebviewPostMessageHandler>,
    pub bun_bridge: Option<WebviewPostMessageHandler>,
    pub internal_bridge: Option<WebviewPostMessageHandler>,
}

#[derive(Clone, Copy)]
pub struct AllowedProtocols {
    pub views: bool,
    pub app_data: bool,
}

impl Default for AllowedProtocols {
    fn default() -> Self {
        Self {
            views: true,
            app_data: false,
        }
    }
}

pub struct WebviewOptions<'a> {
    pub window_id: u32,
    pub host_webview_id: u32,
    pub renderer: Renderer,
    pub url: &'a str,
    pub frame: Rect,
    pub auto_resize: bool,
    pub partition: &'a str,
    pub callbacks: WebviewCallbacks,
    pub secret_key: &'a str,
    pub preload: &'a str,
    pub views_root: &'a str,
    pub allowed_protocols: AllowedProtocols,
    pub sandbox: bool,
    pub start_transparent: bool,
    pub start_passthrough: bool,
    /// Effective only for macOS native WKWebView. Other renderers report false.
    pub spell_check: bool,
}

impl<'a> WebviewOptions<'a> {
    pub fn new(window_id: u32, url: &'a str, frame: Rect) -> Self {
        Self {
            window_id,
            host_webview_id: 0,
            renderer: Renderer::Native,
            url,
            frame,
            auto_resize: true,
            partition: "persist:default",
            callbacks: WebviewCallbacks::default(),
            secret_key: "",
            preload: "",
            views_root: "",
            allowed_protocols: AllowedProtocols::default(),
            sandbox: true,
            start_transparent: false,
            start_passthrough: false,
            spell_check: false,
        }
    }
}

pub struct WGPUViewOptions {
    pub window_id: u32,
    pub frame: Rect,
    pub auto_resize: bool,
    pub start_transparent: bool,
    pub start_passthrough: bool,
}

impl WGPUViewOptions {
    pub fn new(window_id: u32, frame: Rect) -> Self {
        Self {
            window_id,
            frame,
            auto_resize: true,
            start_transparent: false,
            start_passthrough: false,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum TrayButton {
    Unknown,
    Left,
    Right,
    Middle,
}

/// Owned copy of the detailed activation. Alt includes Option and Meta includes Command.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(C)]
pub struct TrayClick {
    pub button: TrayButton,
    pub shift: bool,
    pub control: bool,
    pub alt: bool,
    pub meta: bool,
}

impl TrayClick {
    fn decode(json: &str) -> Option<Self> {
        let fields = insights_json_object_fields(json)?;
        let get = |key: &str| {
            fields
                .iter()
                .find_map(|(name, val)| (name == key).then_some(*val))?
                .parse::<u32>()
                .ok()
        };
        let button = match get("button")? {
            0 => TrayButton::Unknown,
            1 => TrayButton::Left,
            2 => TrayButton::Right,
            3 => TrayButton::Middle,
            _ => return None,
        };
        let flags = get("modifiers")?;
        Some(Self {
            button,
            shift: flags & 1 != 0,
            control: flags & 2 != 0,
            alt: flags & 4 != 0,
            meta: flags & 8 != 0,
        })
    }
}

/// Called before an automatic menu opens. May run on a native thread.
/// Enqueue the owned event; never block or unwind in the callback.
pub type TrayClickHandler = extern "C" fn(u32, TrayClick);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum TrayMenuTrigger {
    PlatformDefault = 0,
    Left = 1,
    Right = 2,
    LeftOrRight = 3,
    Manual = 4,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum TrayMenuPosition {
    Tray,
    Cursor,
    Logical { x: f64, y: f64 },
}

extern "C" fn tray_click_callback(id: u32, json: *const c_char) {
    if json.is_null() {
        return;
    }
    let handler = TRAY_HANDLERS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .iter()
        .find(|tray| tray.id == id)
        .and_then(|tray| tray.click);
    if let Some(handler) = handler {
        // The native JSON is borrowed only until this callback returns.
        if let Some(click) = unsafe { CStr::from_ptr(json) }
            .to_str()
            .ok()
            .and_then(TrayClick::decode)
        {
            handler(id, click);
        }
    }
}

fn tray_rect(read: impl FnOnce(*mut f64) -> u32) -> Result<Rect, DesktopError> {
    let mut out = [f64::NAN; 4];
    desktop_status(read(out.as_mut_ptr()), 0)?;
    let [x, y, w, h] = out;
    if !out.iter().all(|n| n.is_finite())
        || w <= 0.0
        || h <= 0.0
        || !(x + w).is_finite()
        || !(y + h).is_finite()
    {
        return Err(DesktopError::InvalidResponse);
    }
    Ok(Rect::new(x, y, w, h))
}

impl Core {
    /// Serialize tray mutations on the owner thread. Empty text clears the tooltip.
    pub fn set_tray_tooltip(&self, id: u32, text: &str) -> Result<(), DesktopError> {
        if text.len() > 4096 {
            return Err(DesktopError::InvalidArgument);
        }
        let text = CString::new(text).map_err(|_| DesktopError::InvalidArgument)?;
        let set: unsafe extern "C" fn(u32, *const c_char) -> u32 =
            self.desktop_symbol("electrobunSetTrayTooltip")?;
        desktop_status(unsafe { set(id, text.as_ptr()) }, 0)
    }

    /// Add detailed clicks without changing the original tray action handler.
    /// Serialize on the owner thread. Pass None to detach. Failed replacements
    /// keep the prior handler. An in-flight click may complete after removal.
    pub fn set_tray_click_handler(
        &self,
        id: u32,
        handler: Option<TrayClickHandler>,
    ) -> Result<(), DesktopError> {
        let set: unsafe extern "C" fn(u32, Option<StatusItemHandler>) -> u32 =
            self.desktop_symbol("electrobunSetTrayClickHandler")?;
        let owned = |tray: &&mut TrayRegistration| tray.owner == self.tray_owner && tray.id == id;
        {
            let mut trays = TRAY_HANDLERS.lock().unwrap_or_else(|e| e.into_inner());
            let tray = trays
                .iter_mut()
                .find(owned)
                .ok_or(DesktopError::InvalidHandle)?;
            if tray.updating_click {
                return Err(DesktopError::WouldBlock);
            }
            tray.updating_click = true;
        }
        let result = desktop_status(
            unsafe {
                set(
                    id,
                    handler.map(|_| tray_click_callback as StatusItemHandler),
                )
            },
            0,
        );
        let mut trays = TRAY_HANDLERS.lock().unwrap_or_else(|e| e.into_inner());
        let tray = trays
            .iter_mut()
            .find(owned)
            .ok_or(DesktopError::InvalidHandle)?;
        tray.updating_click = false;
        if result.is_ok() {
            tray.click = handler;
        }
        result
    }

    pub fn set_tray_menu_trigger(
        &self,
        id: u32,
        trigger: TrayMenuTrigger,
    ) -> Result<(), DesktopError> {
        let set: unsafe extern "C" fn(u32, u32) -> u32 =
            self.desktop_symbol("electrobunSetTrayMenuTrigger")?;
        desktop_status(unsafe { set(id, trigger as u32) }, 0)
    }

    /// Display the cached menu. Menu actions can remove the tray during this call.
    pub fn popup_tray_menu(&self, id: u32, position: TrayMenuPosition) -> Result<(), DesktopError> {
        let (mode, x, y) = match position {
            TrayMenuPosition::Tray => (0, 0., 0.),
            TrayMenuPosition::Cursor => (1, 0., 0.),
            TrayMenuPosition::Logical { x, y } if x.is_finite() && y.is_finite() => (2, x, y),
            _ => return Err(DesktopError::InvalidArgument),
        };
        let popup: unsafe extern "C" fn(u32, u32, f64, f64) -> u32 =
            self.desktop_symbol("electrobunPopupTrayMenu")?;
        desktop_status(unsafe { popup(id, mode, x, y) }, 0)
    }

    /// Atomically replace the menu items. Create the tray with an action
    /// handler for menu actions. A rejected update preserves the prior menu.
    pub fn update_tray_menu_json(&self, id: u32, menu: &str) -> Result<(), DesktopError> {
        if menu.len() > 1 << 20 {
            return Err(DesktopError::InvalidArgument);
        }
        let json = CString::new(menu).map_err(|_| DesktopError::InvalidArgument)?;
        let set: unsafe extern "C" fn(u32, *const c_char) -> u32 =
            self.desktop_symbol("electrobunUpdateTrayMenu")?;
        desktop_status(unsafe { set(id, json.as_ptr()) }, 0)
    }

    /// Current visible tray rectangle in global top-left logical coordinates.
    /// Never substitute legacy coordinates if this query is unavailable.
    pub fn get_visible_tray_bounds(&self, id: u32) -> Result<Rect, DesktopError> {
        let get: unsafe extern "C" fn(u32, *mut f64) -> u32 =
            self.desktop_symbol("electrobunGetTrayBounds")?;
        tray_rect(|out| unsafe { get(id, out) })
    }

    /// Logical popup placement clamped to the tray monitor's work area.
    pub fn get_tray_popup_bounds(
        &self,
        id: u32,
        width: f64,
        height: f64,
        gap: f64,
    ) -> Result<Rect, DesktopError> {
        if ![width, height, gap].iter().all(|n| n.is_finite())
            || width <= 0.
            || height <= 0.
            || gap < 0.
        {
            return Err(DesktopError::InvalidArgument);
        }
        let get: unsafe extern "C" fn(u32, f64, f64, f64, *mut f64) -> u32 =
            self.desktop_symbol("electrobunGetTrayPopupBounds")?;
        tray_rect(|out| unsafe { get(id, width, height, gap, out) })
    }
}

pub struct TrayOptions<'a> {
    pub title: &'a str,
    pub image: &'a str,
    pub is_template: bool,
    pub width: u32,
    pub height: u32,
}

pub struct NotificationOptions<'a> {
    pub title: &'a str,
    pub body: &'a str,
    pub subtitle: &'a str,
    pub silent: bool,
}

/// Wrapper support, independent of OS notification permission or Focus settings.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct NotificationCapabilities {
    pub click_events: bool,
    pub foreground_presentation: bool,
}

/// The first argument is 0. The JSON belongs to Core and is valid only until
/// the callback returns. Copy it before deferring work. Do not unwind across FFI.
pub type NotificationHandler = extern "C" fn(u32, *const c_char);

pub struct MessageBoxOptions<'a> {
    pub box_type: &'a str,
    pub title: &'a str,
    pub message: &'a str,
    pub detail: &'a str,
    pub buttons: &'a [&'a str],
    pub default_id: c_int,
    pub cancel_id: c_int,
}

pub struct OpenFileDialogOptions<'a> {
    pub starting_folder: &'a str,
    pub allowed_file_types: &'a str,
    pub can_choose_files: bool,
    pub can_choose_directory: bool,
    pub allows_multiple_selection: bool,
}

/// Status only. The host never receives store diagnostics, keys or values
/// through this error. Unavailable also covers missing packaged app identity.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SecretError {
    Unavailable,
    Denied,
    Cancelled,
    Failed,
    InvalidArgument,
    WouldBlock,
    NotFound,
    Locked,
}

impl std::fmt::Display for SecretError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "secret store operation failed ({self:?})")
    }
}

impl std::error::Error for SecretError {}

const SECRET_LIMIT: usize = 2048;

fn wipe_secret(bytes: &mut [u8]) {
    for byte in bytes {
        // SAFETY: each pointer denotes one live, exclusively borrowed byte.
        // Volatile writes survive dead-store elimination before deallocation.
        unsafe { ptr::write_volatile(byte, 0) };
    }
    std::sync::atomic::compiler_fence(Ordering::SeqCst);
}

/// Caller-owned binary secret. Borrow with AsRef and drop promptly to wipe.
/// Avoid copying the data. Any further copies must be wiped by their owner.
/// Intentionally does not implement Debug, Display or Clone.
pub struct SecretBytes(Box<[u8]>);

impl AsRef<[u8]> for SecretBytes {
    fn as_ref(&self) -> &[u8] {
        &self.0
    }
}

impl Drop for SecretBytes {
    fn drop(&mut self) {
        wipe_secret(&mut self.0)
    }
}

struct SecretScratch([u8; SECRET_LIMIT]);

impl Drop for SecretScratch {
    fn drop(&mut self) {
        wipe_secret(&mut self.0)
    }
}

#[derive(Clone, Copy)]
#[repr(u32)]
enum SecretOp {
    Get = 1,
    Set = 2,
    Delete = 3,
}

impl Core {
    /// Trusted host, background workers only. Fetch one binary value from
    /// the OS store scoped to this packaged application and channel.
    /// Keep [SecretBytes] private and drop promptly. No fallback storage.
    pub fn get_secret(&self, key: &str) -> Result<SecretBytes, SecretError> {
        let mut scratch = SecretScratch([0; SECRET_LIMIT]);
        let used = self.secret_call(SecretOp::Get, key, &mut scratch.0)?;
        Ok(SecretBytes(Box::from(&scratch.0[..used])))
    }

    /// Trusted host, background workers only. Store 1..=2048 binary bytes.
    /// The caller retains ownership and should wipe its input after use.
    pub fn set_secret(&self, key: &str, value: &[u8]) -> Result<(), SecretError> {
        if !(1..=SECRET_LIMIT).contains(&value.len()) {
            return Err(SecretError::InvalidArgument);
        }
        // Rust permits key and value to alias. Core requires disjoint buffers.
        let mut scratch = SecretScratch([0; SECRET_LIMIT]);
        let bytes = &mut scratch.0[..value.len()];
        bytes.copy_from_slice(value);
        self.secret_call(SecretOp::Set, key, bytes).map(|_| ())
    }

    /// Trusted host, background workers only. Missing keys return NotFound.
    pub fn delete_secret(&self, key: &str) -> Result<(), SecretError> {
        self.secret_call(SecretOp::Delete, key, &mut []).map(|_| ())
    }

    fn secret_call(&self, op: SecretOp, key: &str, bytes: &mut [u8]) -> Result<usize, SecretError> {
        use SecretError::*;
        if !(1..=256).contains(&key.len()) || key.contains('\0') {
            return Err(InvalidArgument);
        }
        let call: unsafe extern "C" fn(u32, *const u8, u32, *mut u8, u32, *mut u32) -> u32 = self
            ._lib
            .symbol("electrobunSecret")
            .map_err(|_| Unavailable)?;
        let mut used = 0;
        let data = if bytes.is_empty() {
            ptr::null_mut()
        } else {
            bytes.as_mut_ptr()
        };
        let status = unsafe {
            call(
                op as u32,
                key.as_ptr(),
                key.len() as u32,
                data,
                bytes.len() as u32,
                &mut used,
            )
        };
        match status {
            0 => match op {
                SecretOp::Get if (1..=SECRET_LIMIT as u32).contains(&used) => Ok(used as usize),
                SecretOp::Set | SecretOp::Delete if used == 0 => Ok(0),
                _ => Err(Failed),
            },
            1 => Err(Unavailable),
            2 => Err(Denied),
            3 => Err(Cancelled),
            5 => Err(InvalidArgument),
            8 => Err(WouldBlock),
            10 => Err(NotFound),
            11 => Err(Locked),
            _ => Err(Failed),
        }
    }
}

/// Image dimensions in physical pixels. Scale is in thousandths (1000 = 1x).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ImageInfo {
    pub width: u32,
    pub height: u32,
    pub scale: u32,
}

fn image_rgba_len(width: u32, height: u32) -> Option<usize> {
    if !(1..=8192).contains(&width) || !(1..=8192).contains(&height) {
        return None;
    }
    let pixels = width as usize * height as usize;
    (pixels <= 16_777_216).then_some(pixels * 4)
}

impl ImageInfo {
    fn rgba_len(self) -> Option<usize> {
        image_rgba_len(self.width, self.height).filter(|_| (1..=16000).contains(&self.scale))
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ImageFormat {
    /// Top-down tightly packed straight-alpha RGBA8.
    Rgba,
    Png,
    /// Quality 1..=100. Transparent pixels are composited on white.
    Jpeg {
        quality: u8,
    },
}

const IMAGE_ENCODED_LIMIT: usize = 32 << 20;
type ReleaseImageFn = unsafe extern "C" fn(u32) -> u32;

type ImageBytesSink = unsafe extern "C" fn(*mut c_void, *const u8, u32) -> u32;
type ImageCopyToFn = unsafe extern "C" fn(u32, u32, u32, *mut c_void, ImageBytesSink) -> u32;

enum EncodedImageSink {
    Empty,
    Complete(Vec<u8>),
    Failed,
}

unsafe extern "C" fn collect_encoded_image(context: *mut c_void, data: *const u8, len: u32) -> u32 {
    // SAFETY: Core invokes the sink synchronously on this thread, borrowing
    // the stack context and the immutable byte slice only for this call.
    let Some(sink) = (unsafe { context.cast::<EncodedImageSink>().as_mut() }) else {
        return 4;
    };
    let len = len as usize;
    if !matches!(sink, EncodedImageSink::Empty)
        || data.is_null()
        || !(1..=IMAGE_ENCODED_LIMIT).contains(&len)
    {
        *sink = EncodedImageSink::Failed;
        return 4;
    }
    let mut bytes = Vec::new();
    if bytes.try_reserve_exact(len).is_err() {
        *sink = EncodedImageSink::Failed;
        return 4;
    }
    bytes.extend_from_slice(unsafe { std::slice::from_raw_parts(data, len) });
    *sink = EncodedImageSink::Complete(bytes);
    0
}

/// Immutable host-owned pixels. Serialize calls and run expensive operations
/// on a worker. Handles stay private and cannot outlive their originating Core.
#[must_use = "dropping the image releases its handle"]
pub struct NativeImage<'core> {
    core: &'core Core,
    id: u32,
    release: ReleaseImageFn,
}

impl Core {
    fn new_image(
        &self,
        create: impl FnOnce(*mut u32) -> u32,
    ) -> Result<NativeImage<'_>, DesktopError> {
        let release = self.desktop_symbol("electrobunImageRelease")?;
        let mut id = 0;
        desktop_status(create(&mut id), 0)?;
        if id == 0 {
            return Err(DesktopError::InvalidResponse);
        }
        Ok(NativeImage {
            core: self,
            id,
            release,
        })
    }

    /// Create immutable pixels from top-down RGBA8, without row padding
    /// or premultiplication. The input is borrowed only during the call.
    pub fn create_image_rgba(
        &self,
        rgba: &[u8],
        info: ImageInfo,
    ) -> Result<NativeImage<'_>, DesktopError> {
        if info.rgba_len() != Some(rgba.len()) {
            return Err(DesktopError::InvalidArgument);
        }
        let create: unsafe extern "C" fn(*const u8, u32, u32, u32, u32, *mut u32) -> u32 =
            self.desktop_symbol("electrobunImageCreate")?;
        self.new_image(|out| unsafe {
            create(
                rgba.as_ptr(),
                rgba.len() as u32,
                info.width,
                info.height,
                info.scale,
                out,
            )
        })
    }

    /// Decode PNG or JPEG bytes. max_edge=0 keeps the full image, otherwise
    /// fit within the edge limit preserving aspect ratio, without enlargement.
    pub fn decode_image(
        &self,
        encoded: &[u8],
        max_edge: u32,
        scale: u32,
    ) -> Result<NativeImage<'_>, DesktopError> {
        if !(1..=IMAGE_ENCODED_LIMIT).contains(&encoded.len())
            || max_edge > 8192
            || !(1..=16000).contains(&scale)
        {
            return Err(DesktopError::InvalidArgument);
        }
        let decode: unsafe extern "C" fn(*const u8, u32, u32, u32, *mut u32) -> u32 =
            self.desktop_symbol("electrobunImageDecode")?;
        self.new_image(|out| unsafe {
            decode(encoded.as_ptr(), encoded.len() as u32, max_edge, scale, out)
        })
    }
}

impl<'core> NativeImage<'core> {
    pub fn info(&self) -> Result<ImageInfo, DesktopError> {
        let get: unsafe extern "C" fn(u32, *mut u32) -> u32 =
            self.core.desktop_symbol("electrobunImageInfo")?;
        let mut out = [0; 3];
        desktop_status(unsafe { get(self.id, out.as_mut_ptr()) }, 0)?;
        let [width, height, scale] = out;
        let info = ImageInfo {
            width,
            height,
            scale,
        };
        info.rgba_len().ok_or(DesktopError::InvalidResponse)?;
        Ok(info)
    }

    fn transform(
        &self,
        op: u32,
        x: u32,
        y: u32,
        w: u32,
        h: u32,
    ) -> Result<NativeImage<'core>, DesktopError> {
        let transform: unsafe extern "C" fn(u32, u32, u32, u32, u32, u32, *mut u32) -> u32 =
            self.core.desktop_symbol("electrobunImageTransform")?;
        self.core
            .new_image(|out| unsafe { transform(self.id, op, x, y, w, h, out) })
    }

    /// Resize to exact physical dimensions while preserving scale.
    pub fn resize(&self, width: u32, height: u32) -> Result<NativeImage<'core>, DesktopError> {
        if image_rgba_len(width, height).is_none() {
            return Err(DesktopError::InvalidArgument);
        }
        self.transform(1, 0, 0, width, height)
    }

    /// Crop within the source image in physical pixel coordinates.
    pub fn crop(
        &self,
        x: u32,
        y: u32,
        width: u32,
        height: u32,
    ) -> Result<NativeImage<'core>, DesktopError> {
        if image_rgba_len(width, height).is_none() || x > 8192 - width || y > 8192 - height {
            return Err(DesktopError::InvalidArgument);
        }
        self.transform(2, x, y, width, height)
    }

    /// Resample to the new scale while preserving logical size.
    pub fn scale_variant(&self, scale: u32) -> Result<NativeImage<'core>, DesktopError> {
        if !(1..=16000).contains(&scale) {
            return Err(DesktopError::InvalidArgument);
        }
        self.transform(3, 0, 0, scale, 0)
    }

    /// Copy into a caller-owned buffer. PNG and JPEG use a single encode
    /// when supported. Older cores retain bounded probe-and-copy retries.
    pub fn copy(&self, format: ImageFormat) -> Result<Vec<u8>, DesktopError> {
        use DesktopError::*;
        let (kind, quality, limit) = match format {
            ImageFormat::Rgba => (1, 0, self.info()?.rgba_len().ok_or(InvalidResponse)?),
            ImageFormat::Png => (2, 0, IMAGE_ENCODED_LIMIT),
            ImageFormat::Jpeg {
                quality: quality @ 1..=100,
            } => (3, quality as u32, IMAGE_ENCODED_LIMIT),
            _ => return Err(InvalidArgument),
        };
        let copy_to = if format == ImageFormat::Rgba {
            None
        } else {
            self.core
                .desktop_symbol::<ImageCopyToFn>("electrobunImageCopyTo")
                .ok()
        };
        let bytes = if let Some(copy_to) = copy_to {
            let mut sink = EncodedImageSink::Empty;
            let context = ptr::addr_of_mut!(sink).cast::<c_void>();
            // A codec may fail after emission. Never return tentative bytes
            // or start a second encode when the one-pass call reports an error.
            desktop_status(
                unsafe { copy_to(self.id, kind, quality, context, collect_encoded_image) },
                0,
            )?;
            let EncodedImageSink::Complete(bytes) = sink else {
                return Err(InvalidResponse);
            };
            bytes
        } else {
            let copy: unsafe extern "C" fn(u32, u32, u32, *mut u8, u32, *mut u32) -> u32 =
                self.core.desktop_symbol("electrobunImageCopy")?;
            read_bounded_bytes(0, limit, |dst, cap, used| unsafe {
                copy(self.id, kind, quality, dst, cap, used)
            })?
        };
        let valid = match format {
            ImageFormat::Rgba => bytes.len() == limit,
            ImageFormat::Png => bytes.starts_with(PNG_SIGNATURE),
            ImageFormat::Jpeg { .. } => bytes.starts_with(&[0xff, 0xd8]),
        };
        if !valid {
            return Err(InvalidResponse);
        }
        Ok(bytes)
    }

    /// A successful tray update retains the image after this handle is dropped.
    pub fn set_tray_image(&self, tray_id: u32) -> Result<(), DesktopError> {
        let set: unsafe extern "C" fn(u32, u32) -> u32 =
            self.core.desktop_symbol("electrobunSetTrayNativeImage")?;
        desktop_status(unsafe { set(tray_id, self.id) }, 0)
    }

    /// Publish PNG to the host clipboard. For multiple formats, use
    /// [Self::copy] with [ImageFormat::Png] and [Core::write_clipboard].
    pub fn write_clipboard(&self) -> Result<(), DesktopError> {
        let write: unsafe extern "C" fn(u32) -> u32 =
            self.core.desktop_symbol("electrobunWriteClipboardImage")?;
        desktop_status(unsafe { write(self.id) }, 0)
    }

    /// Explicit release reports status. Drop releases automatically otherwise.
    pub fn release(mut self) -> Result<(), DesktopError> {
        let id = mem::take(&mut self.id);
        desktop_status(unsafe { (self.release)(id) }, 0)
    }
}

impl Drop for NativeImage<'_> {
    fn drop(&mut self) {
        if self.id != 0 {
            unsafe { (self.release)(self.id) };
        }
    }
}

/// One atomic clipboard publication by a trusted host. None omits the
/// format. HTML requires an explicit plain-text fallback (which may be empty).
#[derive(Clone, Copy, Default)]
pub struct ClipboardWrite<'a> {
    pub text: Option<&'a str>,
    pub html: Option<&'a str>,
    pub png: Option<&'a [u8]>,
    pub files: Option<&'a [&'a str]>,
}

/// Each read requests exactly one format. Files are never read implicitly.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum ClipboardFormat {
    Text = 1,
    Html = 2,
    Png = 4,
    Files = 8,
}

#[derive(Debug, PartialEq, Eq)]
pub enum ClipboardData {
    Text(String),
    Html(String),
    Png(Vec<u8>),
    Files(Vec<PathBuf>),
}

const CLIPBOARD_TEXT_LIMIT: usize = 4 << 20;
const CLIPBOARD_PNG_LIMIT: usize = 32 << 20;

// These are path strings, not URLs or a CSV list. Bound the decoded data
// independently of the size of the escaped JSON envelope.
fn clipboard_paths(json: &str) -> Option<Vec<PathBuf>> {
    let mut offset = insights_skip_space(json, 0);
    if json.as_bytes().get(offset) != Some(&b'[') {
        return None;
    }
    let mut files = Vec::new();
    let mut remaining: usize = 1 << 20;
    loop {
        if files.len() == 64 {
            return None;
        }
        let (path, end) = decoded_json_string(json, insights_skip_space(json, offset + 1))?;
        if path.len() > FILE_PATH_LIMIT
            || path.contains('\0')
            || !std::path::Path::new(&path).is_absolute()
        {
            return None;
        }
        remaining = remaining.checked_sub(path.len())?;
        files.push(PathBuf::from(path));
        offset = insights_skip_space(json, end);
        match json.as_bytes().get(offset)? {
            b',' => {}
            b']' if insights_skip_space(json, offset + 1) == json.len() => return Some(files),
            _ => return None,
        }
    }
}

fn clipboard_string(value: Option<&str>) -> Result<Option<CString>, DesktopError> {
    value
        .map(|s| {
            if s.len() > CLIPBOARD_TEXT_LIMIT {
                return Err(DesktopError::InvalidArgument);
            }
            CString::new(s).map_err(|_| DesktopError::InvalidArgument)
        })
        .transpose()
}

impl Core {
    /// Trusted hosts only. Publish all requested formats together or report
    /// the native error. Never clear first or fall back to sequential writes.
    /// Core checks PNG structure and dimensions before native publication.
    pub fn write_clipboard(&self, data: ClipboardWrite<'_>) -> Result<(), DesktopError> {
        use DesktopError::InvalidArgument;
        if data.text.is_none()
            && (data.html.is_some() || (data.png.is_none() && data.files.is_none()))
        {
            return Err(InvalidArgument);
        }
        let (png, len) = match data.png {
            Some(png) if png.len() <= CLIPBOARD_PNG_LIMIT && png.starts_with(PNG_SIGNATURE) => {
                (png.as_ptr(), png.len() as u32)
            }
            Some(_) => return Err(InvalidArgument),
            None => (ptr::null(), 0),
        };
        let text = clipboard_string(data.text)?;
        let html = clipboard_string(data.html)?;
        let files = data
            .files
            .map(absolute_file_strings)
            .transpose()?
            .unwrap_or_default();
        let paths: Vec<_> = files.iter().map(|p| p.as_ptr()).collect();
        let write: unsafe extern "C" fn(
            *const c_char,
            *const c_char,
            *const u8,
            u32,
            *const *const c_char,
            u32,
        ) -> u32 = self.desktop_symbol("electrobunWriteClipboard")?;
        desktop_status(
            unsafe {
                write(
                    text.as_ref().map_or(ptr::null(), |s| s.as_ptr()),
                    html.as_ref().map_or(ptr::null(), |s| s.as_ptr()),
                    png,
                    len,
                    if paths.is_empty() {
                        ptr::null()
                    } else {
                        paths.as_ptr()
                    },
                    paths.len() as u32,
                )
            },
            0,
        )
    }

    /// Trusted hosts only. Missing formats return Unavailable. Clipboard data
    /// is untrusted. Do not forward it or grant path access to a guest.
    pub fn read_clipboard(&self, format: ClipboardFormat) -> Result<ClipboardData, DesktopError> {
        use DesktopError::InvalidResponse;
        let read = self.desktop_symbol("electrobunReadClipboard")?;
        let limit = match format {
            ClipboardFormat::Text | ClipboardFormat::Html => CLIPBOARD_TEXT_LIMIT,
            ClipboardFormat::Png => CLIPBOARD_PNG_LIMIT,
            ClipboardFormat::Files => 6 << 20,
        };
        let bytes = read_bounded_snapshot(read, format as u32, limit)?;
        let text = |bytes: Vec<u8>| {
            if bytes.contains(&0) {
                return Err(InvalidResponse);
            }
            String::from_utf8(bytes).map_err(|_| InvalidResponse)
        };
        Ok(match format {
            ClipboardFormat::Text => ClipboardData::Text(text(bytes)?),
            ClipboardFormat::Html => ClipboardData::Html(text(bytes)?),
            ClipboardFormat::Files => {
                ClipboardData::Files(clipboard_paths(&text(bytes)?).ok_or(InvalidResponse)?)
            }
            ClipboardFormat::Png if bytes.starts_with(PNG_SIGNATURE) => ClipboardData::Png(bytes),
            ClipboardFormat::Png => return Err(InvalidResponse),
        })
    }
}

fn absolute_file_strings(paths: &[&str]) -> Result<Vec<CString>, DesktopError> {
    use DesktopError::InvalidArgument;
    if !(1..=64).contains(&paths.len()) {
        return Err(InvalidArgument);
    }
    let mut remaining = 1 << 20;
    let mut strings = Vec::with_capacity(paths.len());
    for &path in paths {
        if path.len() > FILE_PATH_LIMIT
            || path.len() > remaining
            || !std::path::Path::new(path).is_absolute()
        {
            return Err(InvalidArgument);
        }
        remaining -= path.len();
        strings.push(CString::new(path).map_err(|_| InvalidArgument)?);
    }
    Ok(strings)
}

fn read_bounded_snapshot(
    copy: CopySnapshotFn,
    selector: u32,
    limit: usize,
) -> Result<Vec<u8>, DesktopError> {
    read_bounded_bytes(4096, limit, |dst, cap, len| unsafe {
        copy(selector, dst, cap, len)
    })
}

fn read_bounded_bytes(
    initial: usize,
    limit: usize,
    mut copy: impl FnMut(*mut u8, u32, &mut u32) -> u32,
) -> Result<Vec<u8>, DesktopError> {
    let mut bytes = vec![0; initial.min(limit)];
    for attempt in 0..4 {
        let mut len = 0;
        let dst = if bytes.is_empty() {
            ptr::null_mut()
        } else {
            bytes.as_mut_ptr()
        };
        let status = copy(dst, bytes.len() as u32, &mut len);
        match desktop_status(status, len) {
            Ok(()) if len as usize <= bytes.len() => {
                bytes.truncate(len as usize);
                // A large selection can be replaced with a tiny item mid-read.
                if bytes.capacity() > 4096 && bytes.len() < bytes.capacity() / 2 {
                    bytes.shrink_to_fit();
                }
                return Ok(bytes);
            }
            Err(DesktopError::BufferTooSmall(n)) if n > bytes.len() && n <= limit => {
                if attempt == 3 {
                    break;
                }
                bytes
                    .try_reserve_exact(n - bytes.len())
                    .map_err(|_| DesktopError::Failed)?;
                bytes.resize(n, 0);
            }
            Ok(()) | Err(DesktopError::BufferTooSmall(_)) => {
                return Err(DesktopError::InvalidResponse)
            }
            Err(error) => return Err(error),
        }
    }
    Err(DesktopError::WouldBlock)
}

/// Suggested defaults for the native Save As sheet. Extensions are hints
/// such as `&["txt", "tar.gz"]`, without leading dots. Empty fields use OS defaults.
#[derive(Clone, Copy, Default)]
pub struct SaveAsOptions<'a> {
    pub starting_folder: &'a str,
    pub filename: &'a str,
    pub extensions: &'a [&'a str],
}

/// A permanent dispatcher, called at most once on any thread, possibly before
/// [Core::save_as] returns. Only enqueue the token, without blocking or
/// unwinding. Match it to a live [SaveAs] later. Window teardown may omit a
/// wake, and an already queued token may no longer have a live request.
pub type SaveAsWakeHandler = extern "C" fn(u64);

const FILE_PATH_LIMIT: usize = 131072;
type FileRequestActionFn = unsafe extern "C" fn(u32, u64) -> u32;

/// Permanent dispatcher. Enqueue the view ID only. Never wait for user
/// input, block, unwind, or access UI from this callback. It may run inline.
pub type WebviewDownloadWakeHandler = extern "C" fn(u32);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WebviewDownloadPhase {
    Requested,
    Started,
    Progress,
    Completed,
    Cancelled,
    Failed,
    Paused,
}

#[derive(Debug, PartialEq, Eq)]
pub struct WebviewDownloadEvent {
    pub webview_id: u32,
    pub download_id: u32,
    pub phase: WebviewDownloadPhase,
    pub can_pause: bool,
    pub can_resume: bool,
    pub received_bytes: u64,
    pub total_bytes: Option<u64>,
    pub url: String,
    /// Untrusted suggestion only. Never use as an approved destination.
    pub filename: String,
    /// Actual path on Started and Completed. No destination at Requested.
    pub destination_path: Option<PathBuf>,
    pub error_message: String,
}

const DOWNLOAD_PATH_LIMIT: usize = 16 << 10;

impl WebviewDownloadEvent {
    fn decode(id: u32, bytes: &[u8]) -> Result<Self, DesktopError> {
        use DesktopError::InvalidResponse;
        use WebviewDownloadPhase::*;
        let source = std::str::from_utf8(bytes).map_err(|_| InvalidResponse)?;
        let fields = insights_json_object_fields(source).ok_or(InvalidResponse)?;
        let get = |key: &str| {
            fields
                .iter()
                .find_map(|(name, val)| (name == key).then_some(*val))
                .ok_or(InvalidResponse)
        };
        let string = |key| insights_decode_string(get(key)?).ok_or(InvalidResponse);
        let boolean = |key| get(key)?.parse::<bool>().map_err(|_| InvalidResponse);
        let number = |key| get(key)?.parse::<i64>().map_err(|_| InvalidResponse);
        let view = get("webviewId")?
            .parse::<u32>()
            .map_err(|_| InvalidResponse)?;
        let download_id = get("downloadId")?
            .parse::<u32>()
            .map_err(|_| InvalidResponse)?;
        let phase = match string("phase")?.as_str() {
            "requested" => Requested,
            "started" => Started,
            "progress" => Progress,
            "completed" => Completed,
            "cancelled" => Cancelled,
            "failed" => Failed,
            "paused" => Paused,
            _ => return Err(InvalidResponse),
        };
        let path = string("destinationPath")?;
        let destination_path = if path.is_empty() {
            if matches!(phase, Started | Completed) {
                return Err(InvalidResponse);
            }
            None
        } else {
            if phase == Requested
                || path.len() > DOWNLOAD_PATH_LIMIT
                || path.contains('\0')
                || !std::path::Path::new(&path).is_absolute()
            {
                return Err(InvalidResponse);
            }
            Some(PathBuf::from(path))
        };
        let received = number("receivedBytes")?;
        let total = number("totalBytes")?;
        if view != id || download_id == 0 || received < 0 || total < -1 {
            return Err(InvalidResponse);
        }
        Ok(Self {
            webview_id: view,
            download_id,
            phase,
            can_pause: boolean("canPause")?,
            can_resume: boolean("canResume")?,
            received_bytes: received as u64,
            total_bytes: (total >= 0).then_some(total as u64),
            url: string("url")?,
            filename: string("filename")?,
            destination_path,
            error_message: string("errorMessage")?,
        })
    }
}

pub enum WebviewDownloadAction<'a> {
    /// A host-approved absolute destination. Existing files are never silently replaced.
    Accept(&'a str),
    Cancel,
    Pause,
    Resume,
}

/// One consumer per WebView. Keep this handle while the view is live.
/// Dropping it does not restore legacy downloads. Only view teardown
/// detaches the permanent callback and cancels outstanding downloads.
#[must_use = "retain the download consumer until view teardown"]
pub struct WebviewDownloads<'core> {
    _core: &'core Core,
    view_id: u32,
    read: ReadWebviewJsonFn,
    control: unsafe extern "C" fn(u32, u32, u32, *const c_char) -> u32,
}

impl Core {
    /// Trusted host only. Opt in once before any untrusted navigation.
    /// If unavailable, remove the view instead of relying on legacy handling.
    /// Remove configured views before unloading the host callback or Core.
    pub fn configure_webview_downloads(
        &self,
        view_id: u32,
        wake: WebviewDownloadWakeHandler,
    ) -> Result<WebviewDownloads<'_>, DesktopError> {
        if view_id == 0 {
            return Err(DesktopError::InvalidArgument);
        }
        let configure: unsafe extern "C" fn(u32, WebviewDownloadWakeHandler) -> u32 =
            self.desktop_symbol("electrobunConfigureWebviewDownloads")?;
        let consumer = WebviewDownloads {
            _core: self,
            view_id,
            read: self.desktop_symbol("electrobunReadWebviewDownload")?,
            control: self.desktop_symbol("electrobunControlWebviewDownload")?,
        };
        desktop_status(unsafe { configure(view_id, wake) }, 0)?;
        Ok(consumer)
    }
}

impl WebviewDownloads<'_> {
    /// Drain until WouldBlock after each wake. Progress may be coalesced.
    /// Unanswered requests expire, so arrange asynchronous approval promptly.
    pub fn read(&mut self) -> Result<WebviewDownloadEvent, DesktopError> {
        read_webview_json(self.read, self.view_id, 256 << 10, |bytes| {
            WebviewDownloadEvent::decode(self.view_id, bytes)
        })
    }

    /// Controls may wake inline. Pause and resume depend on current capabilities.
    pub fn control(
        &self,
        download_id: u32,
        action: WebviewDownloadAction<'_>,
    ) -> Result<(), DesktopError> {
        use WebviewDownloadAction::*;
        if download_id == 0 {
            return Err(DesktopError::InvalidArgument);
        }
        let (op, path) = match action {
            Accept(path) if path.len() <= DOWNLOAD_PATH_LIMIT => (1, Some(host_destination(path)?)),
            Accept(_) => return Err(DesktopError::InvalidArgument),
            Cancel => (2, None),
            Pause => (3, None),
            Resume => (4, None),
        };
        desktop_status(
            unsafe {
                (self.control)(
                    self.view_id,
                    download_id,
                    op,
                    path.as_ref().map_or(ptr::null(), |s| s.as_ptr()),
                )
            },
            0,
        )
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct WebviewOutputCapabilities {
    pub print_dialog: bool,
    pub pdf: bool,
    pub png_snapshot: bool,
    pub print_page_settings: bool,
    pub pdf_page_settings: bool,
    /// Print success only confirms that the UI was launched. Cancellation
    /// cannot dismiss a dialog once the platform has opened it.
    pub print_dialog_launch_only: bool,
}

/// All lengths are points (72 per inch). Swap width and height for landscape.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct PageSettings {
    pub width: f64,
    pub height: f64,
    pub margin_top: f64,
    pub margin_right: f64,
    pub margin_bottom: f64,
    pub margin_left: f64,
}

impl PageSettings {
    fn encode(self) -> Result<CString, DesktopError> {
        let Self {
            width,
            height,
            margin_top,
            margin_right,
            margin_bottom,
            margin_left,
        } = self;
        if !(36.0..=14400.0).contains(&width)
            || !(36.0..=14400.0).contains(&height)
            || [margin_top, margin_right, margin_bottom, margin_left]
                .iter()
                .any(|&n| !n.is_finite() || n < 0.0)
            || width - margin_left - margin_right < 1.0
            || height - margin_top - margin_bottom < 1.0
        {
            return Err(DesktopError::InvalidArgument);
        }
        CString::new(format!(r#"{{"width":{width:?},"height":{height:?},"marginTop":{margin_top:?},"marginRight":{margin_right:?},"marginBottom":{margin_bottom:?},"marginLeft":{margin_left:?}}}"#)).map_err(|_| DesktopError::InvalidArgument)
    }
}

/// User-initiated output only. None selects the renderer's page defaults.
/// File destinations must be absolute and must not already exist.
pub enum WebviewOutput<'a> {
    PrintDialog {
        settings: Option<PageSettings>,
    },
    Pdf {
        path: &'a str,
        settings: Option<PageSettings>,
    },
    /// Visible viewport, even when another window occludes it.
    PngSnapshot {
        path: &'a str,
    },
}

/// Permanent, thread-safe dispatcher. Enqueue the token only. A wake can
/// occur before start returns. Keep the callback alive through release.
pub type WebviewOutputWakeHandler = extern "C" fn(u64);

#[must_use = "keep the output request until terminal completion"]
pub struct WebviewOutputRequest<'core> {
    request: FileRequest<'core>,
    read: FileRequestActionFn,
}

struct WebviewOutputLifecycle {
    read: FileRequestActionFn,
    cancel: FileRequestActionFn,
    release: FileRequestActionFn,
}

struct GuardedWebviewOutput {
    lifecycle: WebviewOutputLifecycle,
    capture: unsafe extern "C" fn(u32, *mut u64) -> u32,
    start: unsafe extern "C" fn(
        u32,
        u64,
        u32,
        *const c_char,
        *const c_char,
        Option<WebviewOutputWakeHandler>,
        *mut u64,
    ) -> u32,
}

fn output_destination(path: &str, extension: &str) -> Result<CString, DesktopError> {
    if !path
        .get(path.len().saturating_sub(extension.len())..)
        .is_some_and(|s| s.eq_ignore_ascii_case(extension))
    {
        return Err(DesktopError::InvalidArgument);
    }
    host_destination(path)
}

fn host_destination(path: &str) -> Result<CString, DesktopError> {
    if path.len() > FILE_PATH_LIMIT || !std::path::Path::new(path).is_absolute() {
        return Err(DesktopError::InvalidArgument);
    }
    CString::new(path).map_err(|_| DesktopError::InvalidArgument)
}

impl Core {
    /// Query support on this live WebView without initiating any output.
    pub fn webview_output_capabilities(
        &self,
        view_id: u32,
    ) -> Result<WebviewOutputCapabilities, DesktopError> {
        let query: unsafe extern "C" fn(u32, *mut u32) -> u32 =
            self.desktop_symbol("electrobunWebviewOutputCapabilities")?;
        let mut flags = 0;
        desktop_status(unsafe { query(view_id, &mut flags) }, 0)?;
        Ok(WebviewOutputCapabilities {
            print_dialog: flags & 1 != 0,
            pdf: flags & 2 != 0,
            png_snapshot: flags & 4 != 0,
            print_page_settings: flags & 8 != 0,
            pdf_page_settings: flags & 16 != 0,
            print_dialog_launch_only: flags & 32 != 0,
        })
    }

    fn webview_output_lifecycle(&self) -> Result<WebviewOutputLifecycle, DesktopError> {
        Ok(WebviewOutputLifecycle {
            read: self.desktop_symbol("electrobunReadWebviewOutput")?,
            cancel: self.desktop_symbol("electrobunCancelWebviewOutput")?,
            release: self.desktop_symbol("electrobunReleaseWebviewOutput")?,
        })
    }

    fn guarded_webview_output(&self) -> Result<GuardedWebviewOutput, DesktopError> {
        Ok(GuardedWebviewOutput {
            lifecycle: self.webview_output_lifecycle()?,
            capture: self.desktop_symbol("electrobunGetWebviewOutputDocument")?,
            start: self.desktop_symbol("electrobunStartWebviewOutputForDocument")?,
        })
    }

    /// Capture the committed document before prompting for a destination.
    /// Keep this opaque value in the trusted host. It needs no release.
    /// Returns [DesktopError::WouldBlock] while the document is unstable.
    pub fn webview_output_document(&self, view_id: u32) -> Result<u64, DesktopError> {
        let guarded = self.guarded_webview_output()?;
        let mut document = 0;
        desktop_status(unsafe { (guarded.capture)(view_id, &mut document) }, 0)?;
        if document == 0 {
            return Err(DesktopError::InvalidResponse);
        }
        Ok(document)
    }

    /// Start trusted host output after a prompt using [Self::webview_output_document].
    /// Navigation, including a same-URL reload, invalidates the document and
    /// returns [DesktopError::Cancelled]. Never retry with unguarded output.
    pub fn start_webview_output_for_document(
        &self,
        view_id: u32,
        document: u64,
        output: WebviewOutput<'_>,
        wake: Option<WebviewOutputWakeHandler>,
    ) -> Result<WebviewOutputRequest<'_>, DesktopError> {
        if document == 0 {
            return Err(DesktopError::InvalidArgument);
        }
        self.begin_webview_output(view_id, Some(document), output, wake)
    }

    /// Trusted host only. Never accept paths or print commands directly from
    /// a guest. One request owns the view's output slot until released.
    /// This targets the current document. For asynchronous decisions, call
    /// [Self::webview_output_document] before prompting the user.
    pub fn start_webview_output(
        &self,
        view_id: u32,
        output: WebviewOutput<'_>,
        wake: Option<WebviewOutputWakeHandler>,
    ) -> Result<WebviewOutputRequest<'_>, DesktopError> {
        self.begin_webview_output(view_id, None, output, wake)
    }

    fn begin_webview_output(
        &self,
        view_id: u32,
        document: Option<u64>,
        output: WebviewOutput<'_>,
        wake: Option<WebviewOutputWakeHandler>,
    ) -> Result<WebviewOutputRequest<'_>, DesktopError> {
        // Keep legacy immediate validation. Guarded calls use Core's view
        // lookup, including InvalidHandle for a zero view ID.
        if document.is_none() && view_id == 0 {
            return Err(DesktopError::InvalidArgument);
        }
        let (kind, path, settings) = match output {
            WebviewOutput::PrintDialog { settings } => (1, None, settings),
            WebviewOutput::Pdf { path, settings } => {
                (2, Some(output_destination(path, ".pdf")?), settings)
            }
            WebviewOutput::PngSnapshot { path } => {
                (4, Some(output_destination(path, ".png")?), None)
            }
        };
        let settings = settings.map(PageSettings::encode).transpose()?;
        let path_ptr = path.as_ref().map_or(ptr::null(), |s| s.as_ptr());
        let settings_ptr = settings.as_ref().map_or(ptr::null(), |s| s.as_ptr());
        let mut token = 0;
        let (status, lifecycle) = if let Some(document) = document {
            let guarded = self.guarded_webview_output()?;
            let status = unsafe {
                (guarded.start)(
                    view_id,
                    document,
                    kind,
                    path_ptr,
                    settings_ptr,
                    wake,
                    &mut token,
                )
            };
            (status, guarded.lifecycle)
        } else {
            let lifecycle = self.webview_output_lifecycle()?;
            let start: unsafe extern "C" fn(
                u32,
                u32,
                *const c_char,
                *const c_char,
                Option<WebviewOutputWakeHandler>,
                *mut u64,
            ) -> u32 = self.desktop_symbol("electrobunStartWebviewOutput")?;
            let status = unsafe { start(view_id, kind, path_ptr, settings_ptr, wake, &mut token) };
            (status, lifecycle)
        };
        desktop_status(status, 0)?;
        Ok(WebviewOutputRequest {
            request: FileRequest::new(self, view_id, token, lifecycle.cancel, lifecycle.release)?,
            read: lifecycle.read,
        })
    }
}

impl WebviewOutputRequest<'_> {
    pub fn token(&self) -> u64 {
        self.request.token
    }

    /// Check immediately after start, then on wakes. WouldBlock means
    /// pending. All terminal results are repeatable until release.
    pub fn read(&self) -> Result<(), DesktopError> {
        self.request.call(self.read)
    }

    /// Best effort. Cannot retract a completed export or a submitted print.
    pub fn cancel(&self) -> Result<(), DesktopError> {
        self.request.call(self.request.cancel)
    }

    /// Releases the slot after a terminal result. WouldBlock keeps it live.
    pub fn release(&mut self) -> Result<(), DesktopError> {
        self.request.release()
    }
}

struct FileRequest<'core> {
    _core: &'core Core,
    owner: u32,
    token: u64,
    cancel: FileRequestActionFn,
    release: FileRequestActionFn,
}

impl<'core> FileRequest<'core> {
    fn new(
        core: &'core Core,
        owner: u32,
        token: u64,
        cancel: FileRequestActionFn,
        release: FileRequestActionFn,
    ) -> Result<Self, DesktopError> {
        if token == 0 {
            return Err(DesktopError::InvalidResponse);
        }
        Ok(Self {
            _core: core,
            owner,
            token,
            cancel,
            release,
        })
    }
    fn call(&self, action: FileRequestActionFn) -> Result<(), DesktopError> {
        if self.token == 0 {
            return Err(DesktopError::InvalidHandle);
        }
        desktop_status(unsafe { action(self.owner, self.token) }, 0)
    }
    fn release(&mut self) -> Result<(), DesktopError> {
        let result = self.call(self.release);
        if matches!(result, Ok(()) | Err(DesktopError::InvalidHandle)) {
            self.token = 0;
        }
        result
    }
}

impl Drop for FileRequest<'_> {
    fn drop(&mut self) {
        if self.token != 0 {
            let _ = self.call(self.cancel);
            let _ = self.release();
        }
    }
}

/// One nonblocking request tied to its originating Core and window.
/// Retain it until completion. Dropping it abandons the dialog.
#[must_use = "dropping a Save As request cancels and releases it"]
pub struct SaveAs<'core> {
    request: FileRequest<'core>,
    read: unsafe extern "C" fn(u32, u64, *mut u8, u32, *mut u32) -> u32,
}

impl Core {
    /// Open a Save As sheet without waiting for the user. A live window may
    /// own only one request, including unread results. Pass None to check
    /// readiness on a later application event instead of receiving a wake.
    pub fn save_as(
        &self,
        window_id: u32,
        options: SaveAsOptions<'_>,
        wake: Option<SaveAsWakeHandler>,
    ) -> Result<SaveAs<'_>, DesktopError> {
        use DesktopError::InvalidArgument;
        let folder = options.starting_folder;
        let name = options.filename;
        if window_id == 0
            || folder.len() > FILE_PATH_LIMIT
            || (!folder.is_empty() && !std::path::Path::new(folder).is_absolute())
            || name.len() > 255
            || matches!(name, "." | "..")
            || name
                .chars()
                .any(|c| c.is_control() || matches!(c, '/' | '\\' | ':'))
            || options.extensions.len() > 32
            || options.extensions.iter().any(|ext| {
                ext.len() > 63
                    || ext.split('.').any(|part| {
                        part.is_empty()
                            || !part.bytes().all(|c| {
                                c.is_ascii_alphanumeric() || matches!(c, b'+' | b'-' | b'_')
                            })
                    })
            })
        {
            return Err(InvalidArgument);
        }
        let folder = CString::new(folder).map_err(|_| InvalidArgument)?;
        let name = CString::new(name).map_err(|_| InvalidArgument)?;
        let extensions = CString::new(options.extensions.join(",")).map_err(|_| InvalidArgument)?;
        // Never open a dialog unless all operations needed for cleanup exist.
        let start: unsafe extern "C" fn(
            u32,
            *const c_char,
            *const c_char,
            *const c_char,
            Option<SaveAsWakeHandler>,
            *mut u64,
        ) -> u32 = self.desktop_symbol("electrobunSaveAs")?;
        let read = self.desktop_symbol("electrobunReadSaveAs")?;
        let cancel = self.desktop_symbol("electrobunCancelSaveAs")?;
        let release = self.desktop_symbol("electrobunReleaseSaveAs")?;
        let mut token = 0;
        desktop_status(
            unsafe {
                start(
                    window_id,
                    folder.as_ptr(),
                    name.as_ptr(),
                    extensions.as_ptr(),
                    wake,
                    &mut token,
                )
            },
            0,
        )?;
        Ok(SaveAs {
            request: FileRequest::new(self, window_id, token, cancel, release)?,
            read,
        })
    }
}

impl SaveAs<'_> {
    /// The dispatcher token, or zero after release.
    pub fn token(&self) -> u64 {
        self.request.token
    }

    /// Return the selected absolute UTF-8 path only after successful completion.
    /// Results are repeatable. On [DesktopError::WouldBlock] await a wake or
    /// another application event. Never spin on the UI thread.
    pub fn read(&self) -> Result<PathBuf, DesktopError> {
        use DesktopError::*;
        if self.request.token == 0 {
            return Err(InvalidHandle);
        }
        read_file_path(|bytes, capacity, len| unsafe {
            (self.read)(self.request.owner, self.request.token, bytes, capacity, len)
        })
    }

    /// The first terminal outcome wins, even if cancellation races a selection.
    pub fn cancel(&self) -> Result<(), DesktopError> {
        self.request.call(self.request.cancel)
    }

    /// Release a terminal result. Pending requests stay live on WouldBlock.
    pub fn release(&mut self) -> Result<(), DesktopError> {
        self.request.release()
    }
}

/// Permitted operations. Copy is preferred if both are supported. Moving
/// a file is never requested.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum FileActions {
    Copy = 1,
    Link = 2,
    CopyOrLink = 3,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FileAction {
    Copy,
    Link,
}

impl FileAction {
    fn decode(action: u32) -> Result<Self, DesktopError> {
        match action {
            1 => Ok(Self::Copy),
            2 => Ok(Self::Link),
            _ => Err(DesktopError::InvalidResponse),
        }
    }
}

/// One accepted file, in logical coordinates relative to the view's top left.
#[derive(Debug, PartialEq)]
pub struct FileDrop {
    pub path: PathBuf,
    pub x: f64,
    pub y: f64,
    pub action: FileAction,
}

/// Permanent, thread-safe dispatcher. Enqueue the view ID only, even when
/// invoked inline. The owner must revalidate the registration before reading.
pub type FileDropWakeHandler = extern "C" fn(u32);
/// Permanent, thread-safe dispatcher. Enqueue the token only. A wake may
/// precede the return from drag_files, arrive after release, or be omitted
/// when the view is destroyed. Never wait or unwind inside a dispatcher.
pub type DragFilesWakeHandler = extern "C" fn(u64);

/// Observe one drag from a live WGPU view. Releasing or dropping this
/// handle abandons observation and cannot retract an OS drag already started.
#[must_use = "dropping the request releases its result"]
pub struct DragFiles<'core> {
    _core: &'core Core,
    view_id: u32,
    token: u64,
    actions: FileActions,
    read: unsafe extern "C" fn(u32, u64, *mut u32) -> u32,
    release: FileRequestActionFn,
}

impl Core {
    /// Override GPU UI file drops on this WGPU view. Use (None, None) to
    /// detach. Replacing or detaching clears unread drops, as does view
    /// destruction. Revoke any guest permissions scoped to the old registration.
    /// Call on the owner thread without holding UI locks. Detach before
    /// destroying the view. Core drop also detaches remaining registrations.
    pub fn set_file_drop(
        &self,
        view_id: u32,
        actions: Option<FileActions>,
        wake: Option<FileDropWakeHandler>,
    ) -> Result<(), DesktopError> {
        if view_id == 0 || (actions.is_none() && wake.is_some()) {
            return Err(DesktopError::InvalidArgument);
        }
        let set: SetFileDropFn = self.desktop_symbol("electrobunSetFileDrop")?;
        if actions.is_some() {
            let _: ReadFileDropFn = self.desktop_symbol("electrobunReadFileDrop")?;
        }
        // Reserve this view during native dispatch, which may wake inline.
        // Never hold the lock across a UI call. A failed replacement keeps
        // the previous registration eligible for cleanup before unload.
        let previous = {
            let mut targets = self.drop_targets.lock().unwrap_or_else(|e| e.into_inner());
            match targets.insert(view_id, None) {
                Some(None) => return Err(DesktopError::WouldBlock),
                previous => previous.flatten(),
            }
        };
        let result = desktop_status(
            unsafe { set(view_id, actions.map_or(0, |a| a as u32), wake) },
            0,
        );
        let active = match result {
            Ok(()) => actions.map(|_| set),
            Err(DesktopError::InvalidHandle) => None,
            Err(_) => previous,
        };
        let mut targets = self.drop_targets.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(slot) = targets.get_mut(&view_id) {
            if active.is_some() {
                *slot = active;
            } else {
                targets.remove(&view_id);
            }
        }
        result
    }

    /// Drain FIFO drops on the owner thread until [DesktopError::WouldBlock].
    /// Use a single consumer per WGPU view. Grant guests read access only to
    /// files received by this view, only during the current registration.
    pub fn read_file_drop(&self, view_id: u32) -> Result<FileDrop, DesktopError> {
        if view_id == 0 {
            return Err(DesktopError::InvalidArgument);
        }
        let read: ReadFileDropFn = self.desktop_symbol("electrobunReadFileDrop")?;
        let (mut x, mut y, mut action) = (0.0, 0.0, 0);
        let path = read_file_path(|bytes, capacity, len| {
            x = f64::NAN;
            y = f64::NAN;
            action = 0;
            unsafe { read(view_id, bytes, capacity, len, &mut x, &mut y, &mut action) }
        })?;
        if !x.is_finite() || !y.is_finite() {
            return Err(DesktopError::InvalidResponse);
        }
        Ok(FileDrop {
            path,
            x,
            y,
            action: FileAction::decode(action)?,
        })
    }

    /// Start a drag during a primary pointer gesture on this WGPU view.
    /// Do not hold UI locks. Verify host authorization for each path first:
    /// guest-provided filenames alone are never evidence of access.
    pub fn drag_files(
        &self,
        view_id: u32,
        paths: &[&str],
        actions: FileActions,
        wake: Option<DragFilesWakeHandler>,
    ) -> Result<DragFiles<'_>, DesktopError> {
        use DesktopError::InvalidArgument;
        if view_id == 0 {
            return Err(InvalidArgument);
        }
        let strings = absolute_file_strings(paths)?;
        let pointers: Vec<_> = strings.iter().map(|s| s.as_ptr()).collect();
        let start: unsafe extern "C" fn(
            u32,
            *const *const c_char,
            u32,
            u32,
            Option<DragFilesWakeHandler>,
            *mut u64,
        ) -> u32 = self.desktop_symbol("electrobunDragFiles")?;
        let read = self.desktop_symbol("electrobunReadDragFiles")?;
        let release = self.desktop_symbol("electrobunReleaseDragFiles")?;
        let mut token = 0;
        desktop_status(
            unsafe {
                start(
                    view_id,
                    pointers.as_ptr(),
                    pointers.len() as u32,
                    actions as u32,
                    wake,
                    &mut token,
                )
            },
            0,
        )?;
        if token == 0 {
            return Err(DesktopError::InvalidResponse);
        }
        Ok(DragFiles {
            _core: self,
            view_id,
            token,
            actions,
            read,
            release,
        })
    }
}

type SetFileDropFn = unsafe extern "C" fn(u32, u32, Option<FileDropWakeHandler>) -> u32;
type ReadFileDropFn =
    unsafe extern "C" fn(u32, *mut u8, u32, *mut u32, *mut f64, *mut f64, *mut u32) -> u32;

impl DragFiles<'_> {
    pub fn token(&self) -> u64 {
        self.token
    }

    /// Repeatable terminal result. On WouldBlock wait for a wake or a later
    /// application event. Release after observing success, cancellation or error.
    pub fn read(&self) -> Result<FileAction, DesktopError> {
        let mut action = 0;
        desktop_status(
            unsafe { (self.read)(self.view_id, self.token, &mut action) },
            0,
        )?;
        if action & self.actions as u32 == 0 {
            return Err(DesktopError::InvalidResponse);
        }
        FileAction::decode(action)
    }

    pub fn release(mut self) -> Result<(), DesktopError> {
        let token = mem::take(&mut self.token);
        desktop_status(unsafe { (self.release)(self.view_id, token) }, 0)
    }
}

impl Drop for DragFiles<'_> {
    fn drop(&mut self) {
        if self.token != 0 {
            unsafe { (self.release)(self.view_id, self.token) };
        }
    }
}

// Save As and file drops use the same length probe and bounded path ABI.
fn read_file_path(
    mut read: impl FnMut(*mut u8, u32, &mut u32) -> u32,
) -> Result<PathBuf, DesktopError> {
    use DesktopError::*;
    let mut len = 0;
    let status = read(ptr::null_mut(), 0, &mut len);
    match desktop_status(status, len) {
        Err(BufferTooSmall(n)) if (1..=FILE_PATH_LIMIT).contains(&n) => {}
        Ok(()) | Err(BufferTooSmall(_)) => return Err(InvalidResponse),
        Err(error) => return Err(error),
    }
    let mut bytes = vec![0; len as usize];
    let mut written = 0;
    let status = read(bytes.as_mut_ptr(), len, &mut written);
    match desktop_status(status, written) {
        Err(BufferTooSmall(_)) => return Err(InvalidResponse),
        result => result?,
    }
    if written != len || bytes.contains(&0) {
        return Err(InvalidResponse);
    }
    let path = PathBuf::from(String::from_utf8(bytes).map_err(|_| InvalidResponse)?);
    if !path.is_absolute() {
        return Err(InvalidResponse);
    }
    Ok(path)
}

#[derive(Clone, Copy, Default)]
pub struct Point {
    pub x: f64,
    pub y: f64,
}

#[derive(Clone, Copy, Default)]
pub struct Display {
    pub id: i64,
    pub bounds: Rect,
    pub work_area: Rect,
    pub scale_factor: f64,
    pub is_primary: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WindowMode {
    Normal,
    Maximized,
    Minimized,
    Fullscreen,
}

#[derive(Clone, Copy)]
pub struct WindowPlacement {
    pub frame: Rect,
    pub maximized: bool,
}

/// Opt-in logical window placement, compatible with Zig window_state.zig v1.
/// The application supplies a stable label, storage and save timing. Seed
/// this with a normal frame, then observe settled changes only. Keep app
/// defaults if decoding fails or the current desktop cannot be queried.
#[derive(Clone)]
pub struct WindowState {
    label: String,
    normal_bounds: Rect,
    maximized: bool,
}

impl WindowState {
    fn valid(r: Rect) -> bool {
        r.x.is_finite()
            && r.y.is_finite()
            && r.width >= 1.0
            && r.height >= 1.0
            && (r.x + r.width).is_finite()
            && (r.y + r.height).is_finite()
    }

    pub fn new(label: &str, normal_bounds: Rect) -> Result<Self, DesktopError> {
        if label.is_empty()
            || label.len() > 256
            || label.contains('\0')
            || !Self::valid(normal_bounds)
        {
            return Err(DesktopError::InvalidArgument);
        }
        Ok(Self {
            label: label.into(),
            normal_bounds,
            maximized: false,
        })
    }

    /// Never save a transient, maximized or fullscreen frame as normal bounds.
    pub fn observe(&mut self, mode: WindowMode, frame: Rect) -> Result<(), DesktopError> {
        match mode {
            WindowMode::Normal => {
                if !Self::valid(frame) {
                    return Err(DesktopError::InvalidArgument);
                }
                self.normal_bounds = frame;
                self.maximized = false;
            }
            WindowMode::Maximized => self.maximized = true,
            WindowMode::Minimized | WindowMode::Fullscreen => {}
        }
        Ok(())
    }

    pub fn encode(&self) -> String {
        let r = self.normal_bounds;
        format!(
            r#"{{"schemaVersion":1,"label":{},"normalBounds":{{"x":{:?},"y":{:?},"width":{:?},"height":{:?}}},"maximized":{}}}"#,
            json_string_literal(&self.label),
            r.x,
            r.y,
            r.width,
            r.height,
            self.maximized
        )
    }

    pub fn decode(label: &str, json: &str) -> Result<Self, DesktopError> {
        use DesktopError::InvalidArgument;
        if json.len() > 4096 {
            return Err(InvalidArgument);
        }
        let fields = insights_json_object_fields(json).ok_or(InvalidArgument)?;
        let field = |key: &str| {
            fields
                .iter()
                .find_map(|(k, v)| (k == key).then_some(*v))
                .ok_or(InvalidArgument)
        };
        if field("schemaVersion")? != "1"
            || insights_decode_string(field("label")?).as_deref() != Some(label)
        {
            return Err(InvalidArgument);
        }
        let bounds = insights_json_object_fields(field("normalBounds")?).ok_or(InvalidArgument)?;
        let number = |key: &str| {
            bounds
                .iter()
                .find_map(|(k, v)| (k == key).then_some(*v))
                .and_then(|v| v.parse::<f64>().ok())
                .ok_or(InvalidArgument)
        };
        let mut state = Self::new(
            label,
            Rect::new(
                number("x")?,
                number("y")?,
                number("width")?,
                number("height")?,
            ),
        )?;
        state.maximized = match field("maximized")? {
            "true" => true,
            "false" => false,
            _ => return Err(InvalidArgument),
        };
        Ok(state)
    }

    /// Use a single get_all_displays snapshot. Apply the returned frame
    /// first, then maximize if requested. No backing-scale conversion.
    pub fn restore(
        &self,
        core: &Core,
        displays: &[Display],
    ) -> Result<WindowPlacement, DesktopError> {
        let index = core.best_display(displays, self.normal_bounds)?;
        self.fit(displays[index].work_area)
    }

    /// Fit the full frame inside an already selected logical work area.
    pub fn fit(&self, area: Rect) -> Result<WindowPlacement, DesktopError> {
        if !Self::valid(area) {
            return Err(DesktopError::InvalidArgument);
        }
        let saved = self.normal_bounds;
        let width = saved.width.min(area.width);
        let height = saved.height.min(area.height);
        Ok(WindowPlacement {
            frame: Rect::new(
                saved.x.clamp(area.x, area.x + (area.width - width)),
                saved.y.clamp(area.y, area.y + (area.height - height)),
                width,
                height,
            ),
            maximized: self.maximized,
        })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PowerSource {
    External,
    Battery,
}

/// Unknown preferences are None, independent of values carried in the flags.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct PowerState {
    pub source: Option<PowerSource>,
    pub battery_present: Option<bool>,
    pub charging: Option<bool>,
    pub battery_percent: Option<u8>,
    pub session_locked: Option<bool>,
    pub supports_sleep_wake_events: bool,
}

impl PowerState {
    pub fn from_raw(available: u32, flags: u32, percent: u32) -> Result<Self, DesktopError> {
        let known = |bit| (available & bit != 0).then_some(flags & bit != 0);
        if available & 8 != 0 && percent > 100 {
            return Err(DesktopError::InvalidResponse);
        }
        Ok(Self {
            source: known(1).map(|external| {
                if external {
                    PowerSource::External
                } else {
                    PowerSource::Battery
                }
            }),
            battery_present: known(2),
            charging: known(4),
            battery_percent: (available & 8 != 0).then_some(percent as u8),
            session_locked: known(16),
            supports_sleep_wake_events: available & 32 != 0,
        })
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PowerEvent {
    StateChanged(PowerState),
    WillSleep(PowerState),
    DidWake(PowerState),
}

impl PowerEvent {
    pub fn from_raw(
        event: u32,
        available: u32,
        flags: u32,
        percent: u32,
    ) -> Result<Self, DesktopError> {
        let state = PowerState::from_raw(available, flags, percent)?;
        match event {
            0 => Ok(Self::StateChanged(state)),
            1 => Ok(Self::WillSleep(state)),
            2 => Ok(Self::DidWake(state)),
            _ => Err(DesktopError::InvalidResponse),
        }
    }
}

/// Permanent dispatcher receiving (event, available, flags, percent) on the
/// native UI thread. Only enqueue [PowerEvent::from_raw] or the four words.
/// Never block, unwind, initiate shutdown or drop the final Core reference.
pub type PowerEventHandler = extern "C" fn(u32, u32, u32, u32);
type SetPowerEventFn = unsafe extern "C" fn(Option<PowerEventHandler>) -> u32;

// Core has one observer per loaded library. Track Rust clients by stable
// allocation identity, independent of Core moves and reused callback addresses.
struct PowerClient(SetPowerEventFn);

#[derive(Default)]
struct PowerSlot {
    owner: Option<usize>,
    changing: bool,
}

impl PowerClient {
    fn change(
        &self,
        handler: Option<PowerEventHandler>,
        dropping: bool,
    ) -> Result<(), DesktopError> {
        use std::collections::BTreeMap;
        static SLOTS: Mutex<BTreeMap<usize, PowerSlot>> = Mutex::new(BTreeMap::new());
        let slots = || SLOTS.lock().unwrap_or_else(|e| e.into_inner());
        let setter = self.0 as usize;
        let client = self as *const Self as usize;
        let replacing = {
            let mut all = slots();
            if handler.is_none() && !all.contains_key(&setter) {
                return Ok(());
            }
            let slot = all.entry(setter).or_default();
            if slot.changing {
                // A replacement in progress owns cleanup if it fails after
                // the old client has gone away.
                if dropping && slot.owner == Some(client) {
                    slot.owner = None;
                }
                return Err(DesktopError::WouldBlock);
            }
            if handler.is_none() && slot.owner != Some(client) {
                return Ok(());
            }
            slot.changing = true;
            slot.owner.is_some()
        };
        // Native dispatch may synchronously reenter the SDK.
        let result = desktop_status(unsafe { (self.0)(handler) }, 0);
        let mut all = slots();
        let slot = all.get_mut(&setter).unwrap();
        if result.is_ok() || dropping {
            slot.owner = handler.map(|_| client);
        }
        if slot.owner.is_some() {
            slot.changing = false;
        } else {
            if result.is_err() && replacing && !dropping {
                drop(all);
                unsafe { (self.0)(None) };
                all = slots();
            }
            all.remove(&setter);
        }
        result
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum SleepInhibitorKind {
    IdleSystem = 1,
    IdleSystemAndDisplay = 2,
}

struct Inhibitors {
    acquire: unsafe extern "C" fn(u32, *const c_char, *mut u64) -> u32,
    release: unsafe extern "C" fn(u64) -> u32,
    owned: Mutex<Vec<u64>>,
}

impl Inhibitors {
    fn release_token(&self, token: u64) -> Result<(), DesktopError> {
        // A release consumes the token even on error. Never hold the lock across FFI.
        {
            let mut owned = self.owned.lock().unwrap_or_else(|e| e.into_inner());
            let index = owned
                .iter()
                .position(|&id| id == token)
                .ok_or(DesktopError::InvalidHandle)?;
            owned.swap_remove(index);
        }
        desktop_status(unsafe { (self.release)(token) }, 0)
    }
}

/// Prevents idle sleep only. Does not override user sleep or screen lock.
/// Scope to the work that requires it and release before UI shutdown.
#[must_use = "dropping the guard releases the sleep inhibitor"]
pub struct SleepInhibitor<'core> {
    functions: &'core Inhibitors,
    token: u64,
}

impl SleepInhibitor<'_> {
    /// Consume the handle even when the platform reports a release error.
    pub fn release(mut self) -> Result<(), DesktopError> {
        let token = mem::take(&mut self.token);
        self.functions.release_token(token)
    }
}

impl Drop for SleepInhibitor<'_> {
    fn drop(&mut self) {
        if self.token != 0 {
            let _ = self.functions.release_token(self.token);
        }
    }
}

impl Core {
    pub fn get_power_state(&self) -> Result<PowerState, DesktopError> {
        let get: unsafe extern "C" fn(*mut u32, *mut u32, *mut u32) -> u32 =
            self.desktop_symbol("electrobunGetPowerState")?;
        let (mut available, mut flags, mut percent) = (0, 0, 0);
        desktop_status(unsafe { get(&mut available, &mut flags, &mut percent) }, 0)?;
        PowerState::from_raw(available, flags, percent)
    }

    /// Register once on the owner thread and read [Core::get_power_state]
    /// for the initial snapshot. A successful registration replaces the prior
    /// process-wide handler. Only the current Rust owner detaches on None or drop.
    /// Serialize changes through this SDK instance. Registrations made outside
    /// it cannot be tracked. Pass None to detach before stopping the UI.
    pub fn set_power_event_handler(
        &self,
        handler: Option<PowerEventHandler>,
    ) -> Result<(), DesktopError> {
        let set: SetPowerEventFn = self.desktop_symbol("electrobunSetPowerEventHandler")?;
        self.power_client
            .get_or_init(|| Box::new(PowerClient(set)))
            .change(handler, false)
    }

    /// Acquire a scoped inhibitor using a short human-readable UTF-8 reason.
    pub fn acquire_sleep_inhibitor(
        &self,
        kind: SleepInhibitorKind,
        reason: &str,
    ) -> Result<SleepInhibitor<'_>, DesktopError> {
        if !(1..=255).contains(&reason.len()) {
            return Err(DesktopError::InvalidArgument);
        }
        let reason = CString::new(reason).map_err(|_| DesktopError::InvalidArgument)?;
        let functions = self
            .inhibitors
            .get_or_init(|| {
                // Verify the complete service ABI. Only the process owner may
                // release all inhibitors, never an individual SDK client.
                let _: unsafe extern "C" fn() -> u32 =
                    self.desktop_symbol("electrobunReleaseAllSleepInhibitors")?;
                Ok(Inhibitors {
                    acquire: self.desktop_symbol("electrobunAcquireSleepInhibitor")?,
                    release: self.desktop_symbol("electrobunReleaseSleepInhibitor")?,
                    owned: Mutex::new(Vec::new()),
                })
            })
            .as_ref()
            .map_err(|error| *error)?;
        let mut token = 0;
        desktop_status(
            unsafe { (functions.acquire)(kind as u32, reason.as_ptr(), &mut token) },
            0,
        )?;
        if token == 0 {
            return Err(DesktopError::InvalidResponse);
        }
        functions
            .owned
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .push(token);
        Ok(SleepInhibitor { functions, token })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SystemColorScheme {
    Light,
    Dark,
}

/// System preferences, independent of the application's theme override.
/// None means the platform cannot report that preference.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct SystemAppearance {
    pub color_scheme: Option<SystemColorScheme>,
    /// Straight-alpha sRGB in 0xRRGGBBAA order.
    pub accent_rgba: Option<u32>,
    pub high_contrast: Option<bool>,
    pub reduced_motion: Option<bool>,
}

impl SystemAppearance {
    /// Decode the three words delivered by [SystemAppearanceChangeHandler].
    pub fn from_raw(available: u32, flags: u32, accent_rgba: u32) -> Self {
        const SCHEME: u32 = 1;
        const ACCENT: u32 = 2;
        const CONTRAST: u32 = 4;
        const MOTION: u32 = 8;
        let preference = |bit| (available & bit != 0).then_some(flags & bit != 0);
        Self {
            color_scheme: preference(SCHEME).map(|dark| {
                if dark {
                    SystemColorScheme::Dark
                } else {
                    SystemColorScheme::Light
                }
            }),
            accent_rgba: (available & ACCENT != 0).then_some(accent_rgba),
            high_contrast: preference(CONTRAST),
            reduced_motion: preference(MOTION),
        }
    }
}

/// Permanent callback receiving (available, flags, accent_rgba). May run on
/// the UI thread. Only enqueue [SystemAppearance::from_raw] or the three
/// words. Never block, unwind, or drop the final Core reference here.
pub type SystemAppearanceChangeHandler = extern "C" fn(u32, u32, u32);
type SetAppearanceFn = unsafe extern "C" fn(Option<SystemAppearanceChangeHandler>) -> u32;

/// Called on the UI thread. Schedule a fresh snapshot on the application
/// loop, without blocking, unwinding or dropping the last Core reference.
pub type DisplayChangeHandler = extern "C" fn();
type SetDisplayChangeFn = unsafe extern "C" fn(Option<DisplayChangeHandler>) -> u32;
type CopySnapshotFn = unsafe extern "C" fn(u32, *mut u8, u32, *mut u32) -> u32;
type ConvertDisplayFn = unsafe extern "C" fn(*const f64, *const f64, *mut f64) -> u32;

fn read_display_snapshot(copy: CopySnapshotFn, primary: bool) -> Result<String, DesktopError> {
    let bytes = read_bounded_snapshot(copy, primary.into(), 1 << 20)?;
    if bytes.is_empty() {
        return Err(DesktopError::InvalidResponse);
    }
    String::from_utf8(bytes).map_err(|_| DesktopError::InvalidResponse)
}

// Keep the Rust SDK's public layout independent of Core's packed doubles.
fn rect_values(rect: Rect) -> [f64; 4] {
    [rect.x, rect.y, rect.width, rect.height]
}

fn display_record(display: &Display) -> [f64; 6] {
    let [x, y, width, height] = rect_values(display.bounds);
    [
        x,
        y,
        width,
        height,
        display.scale_factor,
        u8::from(display.is_primary).into(),
    ]
}

fn convert_rect(
    convert: ConvertDisplayFn,
    display: &Display,
    input: Rect,
) -> Result<Rect, DesktopError> {
    let mut out = [0.0; 4];
    desktop_status(
        unsafe {
            convert(
                display_record(display).as_ptr(),
                rect_values(input).as_ptr(),
                out.as_mut_ptr(),
            )
        },
        0,
    )?;
    let [x, y, width, height] = out;
    if !out.iter().all(|n| n.is_finite()) || width <= 0.0 || height <= 0.0 {
        return Err(DesktopError::InvalidResponse);
    }
    Ok(Rect::new(x, y, width, height))
}

#[derive(Clone)]
pub struct Paths {
    pub home: String,
    pub app_data: String,
    pub config: String,
    pub cache: String,
    pub temp: String,
    pub logs: String,
    pub documents: String,
    pub downloads: String,
    pub desktop: String,
    pub pictures: String,
    pub music: String,
    pub videos: String,
    pub user_data: String,
    pub user_cache: String,
    pub user_logs: String,
}

impl Paths {
    pub fn resolve(app_info: &AppInfo) -> Result<Self, String> {
        let home = home_dir()?;
        let app_data = app_data_dir(&home);
        let config = config_dir(&home);
        let cache = cache_dir(&home);
        let temp = temp_dir();
        let logs = logs_dir(&home);
        let documents = user_dir(&home, "Documents");
        let downloads = user_dir(&home, "Downloads");
        let desktop = user_dir(&home, "Desktop");
        let pictures = user_dir(&home, "Pictures");
        let music = user_dir(&home, "Music");
        let videos = user_dir(&home, "Videos");

        Ok(Self {
            home,
            user_data: app_scoped_dir(&app_data, app_info),
            user_cache: app_scoped_dir(&cache, app_info),
            user_logs: app_scoped_dir(&logs, app_info),
            app_data,
            config,
            cache,
            temp,
            logs,
            documents,
            downloads,
            desktop,
            pictures,
            music,
            videos,
        })
    }
}

pub struct BundlePaths {
    pub exe_dir: PathBuf,
    pub resources_dir: PathBuf,
}

pub struct WgpuAdapterDevice {
    pub adapter: *mut c_void,
    pub device: *mut c_void,
}

pub struct WgpuNative {
    _lib: dynlib::DynamicLibrary,
    create_instance: unsafe extern "C" fn(*const c_void) -> *mut c_void,
    device_get_queue: unsafe extern "C" fn(*mut c_void) -> *mut c_void,
}

unsafe impl Send for WgpuNative {}
unsafe impl Sync for WgpuNative {}

impl WgpuNative {
    pub fn load() -> Result<Self, String> {
        let bundle_paths = resolve_bundle_paths()?;
        let lib_path = bundle_paths.exe_dir.join(wgpu_library_name());
        let lib = dynlib::DynamicLibrary::open(&lib_path)?;

        Ok(Self {
            create_instance: lib.symbol("wgpuCreateInstance")?,
            device_get_queue: lib.symbol("wgpuDeviceGetQueue")?,
            _lib: lib,
        })
    }

    pub fn symbol<T: Copy>(&self, name: &str) -> Result<T, String> {
        self._lib.symbol(name)
    }

    pub fn create_instance(&self) -> Result<*mut c_void, String> {
        let instance = unsafe { (self.create_instance)(std::ptr::null()) };
        if instance.is_null() {
            Err("failed to create WGPU instance".to_string())
        } else {
            Ok(instance)
        }
    }

    pub fn device_get_queue(&self, device: *mut c_void) -> Result<*mut c_void, String> {
        let queue = unsafe { (self.device_get_queue)(device) };
        if queue.is_null() {
            Err("failed to get WGPU queue".to_string())
        } else {
            Ok(queue)
        }
    }

    /// Drops one owned queue reference.
    ///
    /// # Safety
    /// Pass a live queue obtained from this library. Call once per successful
    /// get_queue or device_get_queue, even for repeated identical pointers.
    pub unsafe fn release_queue(&self, queue: *mut c_void) {
        self.release("wgpuQueueRelease", queue);
    }

    fn release(&self, name: &str, ptr: *mut c_void) {
        if !ptr.is_null() {
            if let Ok(release) = self.symbol::<unsafe extern "C" fn(*mut c_void)>(name) {
                unsafe { release(ptr) };
            }
        }
    }
}

#[derive(Clone, Copy)]
pub struct WgpuContext {
    pub view_ptr: *mut c_void,
    pub instance_ptr: *mut c_void,
    pub surface_ptr: *mut c_void,
    pub adapter_ptr: *mut c_void,
    pub device_ptr: *mut c_void,
}

impl WgpuContext {
    const EMPTY: Self = Self {
        view_ptr: std::ptr::null_mut(),
        instance_ptr: std::ptr::null_mut(),
        surface_ptr: std::ptr::null_mut(),
        adapter_ptr: std::ptr::null_mut(),
        device_ptr: std::ptr::null_mut(),
    };

    /// Retires the owned Dawn handles and clears this value. Repeated calls
    /// on the same value are harmless. The native view remains borrowed.
    ///
    /// # Safety
    /// Release only the original context, with the same live Core and Dawn
    /// library, before removing its native view. Stop rendering and release
    /// all frame, pipeline, buffer and queue references first. Copies borrow
    /// the handles and must not be released separately or used afterwards.
    pub unsafe fn release(&mut self, core: &Core, native: &WgpuNative) {
        self.release_owned(core, native);
    }

    fn release_owned(&mut self, core: &Core, native: &WgpuNative) {
        let owned = std::mem::replace(self, Self::EMPTY);
        if !owned.surface_ptr.is_null() {
            // The Windows wrapper must retire its bridge and HWND mapping
            // before releasing the device. Other wrappers defer to Dawn.
            native.release("wgpuSurfaceUnconfigure", owned.surface_ptr);
            let released = core
                ._lib
                .symbol::<unsafe extern "C" fn(*mut c_void) -> bool>("wgpuReleaseSurfaceForView")
                .is_ok_and(|f| unsafe { f(owned.surface_ptr) });
            if !released {
                native.release("wgpuSurfaceRelease", owned.surface_ptr);
            }
        }
        native.release("wgpuDeviceRelease", owned.device_ptr);
        native.release("wgpuAdapterRelease", owned.adapter_ptr);
        native.release("wgpuInstanceRelease", owned.instance_ptr);
    }

    pub fn create_for_view(
        core: &Core,
        native: &WgpuNative,
        view_ptr: *mut c_void,
    ) -> Result<Self, String> {
        let mut ctx = Self {
            view_ptr,
            instance_ptr: native.create_instance()?,
            ..Self::EMPTY
        };
        ctx.surface_ptr = match core.wgpu_create_surface_for_view(ctx.instance_ptr, view_ptr) {
            Ok(surface) => surface,
            Err(err) => {
                ctx.release_owned(core, native);
                return Err(err);
            }
        };
        let (pair, status) = core.wgpu_adapter_device(ctx.instance_ptr, ctx.surface_ptr);
        ctx.adapter_ptr = pair.adapter;
        ctx.device_ptr = pair.device;
        if let Err(err) = status {
            ctx.release_owned(core, native);
            return Err(err);
        }
        Ok(ctx)
    }

    pub fn create_for_wgpu_view(
        core: &Core,
        native: &WgpuNative,
        wgpu_view_id: u32,
    ) -> Result<Self, String> {
        let view_ptr = core.get_wgpu_view_pointer(wgpu_view_id)?;
        Self::create_for_view(core, native, view_ptr)
    }

    /// Returns an owned reference. Balance each call with WgpuNative::release_queue.
    pub fn get_queue(&self, native: &WgpuNative) -> Result<*mut c_void, String> {
        if self.device_ptr.is_null() {
            return Err("WGPU context has no live device".to_string());
        }
        native.device_get_queue(self.device_ptr)
    }
}

pub fn resolve_bundle_paths() -> Result<BundlePaths, String> {
    let exe_path = std::env::current_exe()
        .map_err(|err| format!("failed to resolve executable path: {err}"))?;
    let exe_dir = exe_path
        .parent()
        .ok_or_else(|| "executable path has no parent".to_string())?
        .to_path_buf();
    let resources_dir = exe_dir.join("..").join("Resources");

    Ok(BundlePaths {
        exe_dir,
        resources_dir,
    })
}

pub fn resolve_app_info_from_bundle(bundle_paths: &BundlePaths) -> Result<AppInfo, String> {
    let version_json_path = bundle_paths.resources_dir.join("version.json");
    let version_json = fs::read_to_string(&version_json_path)
        .map_err(|err| format!("failed to read {}: {err}", version_json_path.display()))?;

    Ok(AppInfo {
        identifier: json_string_field(&version_json, "identifier")
            .unwrap_or_else(|| "sh.blackboard.electrobun".to_string()),
        name: json_string_field(&version_json, "name").unwrap_or_else(|| "Electrobun".to_string()),
        channel: json_string_field(&version_json, "channel").unwrap_or_else(|| "dev".to_string()),
    })
}

/// Reads `runtime.exitOnLastWindowClosed` out of the bundled
/// Resources/build.json, the same value the JS SDK reads through BuildConfig.
/// Anything missing or malformed falls back to the documented default: quit when
/// the last window closes.
pub fn exit_on_last_window_closed_from_build_config(bundle_paths: &BundlePaths) -> bool {
    let Ok(build_json) = fs::read_to_string(bundle_paths.resources_dir.join("build.json")) else {
        return true;
    };
    let Some(runtime_object) = json_object_field(&build_json, "runtime") else {
        return true;
    };
    json_bool_field(runtime_object, "exitOnLastWindowClosed").unwrap_or(true)
}

/// Reads the app-wide RPC mode before any WebView starts. Missing metadata
/// keeps the WebSocket default; invalid explicit modes never enable sockets.
pub fn webview_host_transport_enabled_from_build_config(bundle_paths: &BundlePaths) -> Result<bool, String> {
    let path = bundle_paths.resources_dir.join("build.json");
    match fs::read_to_string(&path) {
        Ok(contents) => webview_host_transport_enabled_from_json(&contents),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(true),
        Err(error) => Err(format!("failed to read {}: {error}", path.display())),
    }
}

pub fn webview_host_transport_enabled_from_json(source: &str) -> Result<bool, String> {
    let invalid = || "runtime.rpcTransport must be \"websocket\" or \"native\"".to_string();
    let root = insights_json_object_fields(source).ok_or_else(invalid)?;
    let Some((_, runtime)) = root.iter().find(|(name, _)| name == "runtime") else { return Ok(true); };
    let runtime = insights_json_object_fields(runtime).ok_or_else(invalid)?;
    let Some((_, value)) = runtime.iter().find(|(name, _)| name == "rpcTransport") else { return Ok(true); };
    match insights_decode_string(value).as_deref() {
        Some("native") => Ok(false),
        Some("websocket") => Ok(true),
        _ => Err(invalid()),
    }
}

pub const DEFAULT_INSIGHTS_API_URL: &str = "https://api.electrobun.dev";

/// App-scoped installation identity shared by managed updates and Insights.
/// Configuring this local identity never enables analytics or starts a session.
#[derive(Clone, Debug, Default)]
pub struct InstallationConfig {
    /// Optional managed-service app ID used to migrate an older Insights identity.
    pub app_id: Option<String>,
    /// Use the same directory as Insights to preserve existing installation IDs.
    pub storage_path: String,
}

impl InstallationConfig {
    fn to_json(&self) -> String {
        let mut json = format!("{{\"storagePath\":{}", json_string_literal(&self.storage_path));
        if let Some(app_id) = &self.app_id {
            json.push_str(&format!(",\"appId\":{}", json_string_literal(app_id)));
        }
        json.push('}');
        json
    }
}

/// Resolves the app's shared identity, with or without managed services.
/// The Insights collection preference does not affect installation identity.
pub fn installation_config_from_bundle(bundle_paths: &BundlePaths) -> Option<InstallationConfig> {
    let build_json = fs::read_to_string(bundle_paths.resources_dir.join("build.json")).ok()?;
    let version_json = fs::read_to_string(bundle_paths.resources_dir.join("version.json")).ok()?;
    let app_info = insights_app_info_from_json(&version_json)?;
    let storage_path = PathBuf::from(Paths::resolve(&app_info).ok()?.user_data)
        .join("insights")
        .to_string_lossy()
        .into_owned();
    installation_config_from_json(&build_json, &version_json, storage_path)
}

fn installation_config_from_json(
    build_json: &str,
    version_json: &str,
    storage_path: String,
) -> Option<InstallationConfig> {
    insights_json_object_fields(build_json)?;
    insights_json_object_fields(version_json)?;
    let mut app_id: Option<String> = None;
    for (source, key) in [
        (build_json, "insights"),
        (build_json, "managed"),
        (version_json, "managed"),
    ] {
        if let Some(settings) = insights_json_field(source, key) {
            // Optional settings may be null when the corresponding service is off.
            if settings == "null" {
                continue;
            }
            let candidate = insights_json_string(settings, "appId")?;
            if candidate.is_empty()
                || app_id.as_ref().is_some_and(|existing| existing != &candidate)
            {
                return None;
            }
            app_id = Some(candidate);
        }
    }
    Some(InstallationConfig {
        app_id,
        storage_path,
    })
}

/// Native Electrobun Insights configuration. Network requests and the bounded
/// offline queue are owned by the core, independently of the update mechanism.
#[derive(Clone, Debug)]
pub struct InsightsConfig {
    pub app_id: String,
    /// Defaults to Electrobun Insights; override only for local or staging services.
    pub api_url: String,
    /// Parent directory for app-scoped identity and queued events.
    pub storage_path: String,
    /// Initial collection preference, disabled unless explicitly enabled.
    /// The native core preserves a user's later runtime choice across launches.
    pub enabled: bool,
    pub version: String,
    pub build_hash: String,
    pub channel: String,
    pub distribution: String,
    pub update_authority: String,
    pub platform: String,
    pub arch: String,
}

impl Default for InsightsConfig {
    fn default() -> Self {
        Self {
            app_id: String::new(),
            api_url: DEFAULT_INSIGHTS_API_URL.into(),
            storage_path: String::new(),
            enabled: false,
            version: "0.0.0".into(),
            build_hash: String::new(),
            channel: "dev".into(),
            distribution: "direct".into(),
            update_authority: "direct".into(),
            platform: if cfg!(target_os = "macos") {
                "macos"
            } else if cfg!(target_os = "windows") {
                "win"
            } else {
                std::env::consts::OS
            }
            .into(),
            arch: match std::env::consts::ARCH {
                "aarch64" => "arm64",
                "x86_64" => "x64",
                arch => arch,
            }
            .into(),
        }
    }
}

impl InsightsConfig {
    fn to_json(&self) -> String {
        let fields = [
            ("appId", &self.app_id),
            ("apiUrl", &self.api_url),
            ("storagePath", &self.storage_path),
            ("version", &self.version),
            ("buildHash", &self.build_hash),
            ("channel", &self.channel),
            ("distribution", &self.distribution),
            ("updateAuthority", &self.update_authority),
            ("platform", &self.platform),
            ("arch", &self.arch),
        ];
        let mut json = format!("{{\"enabled\":{}", self.enabled);
        for (name, value) in fields {
            json.push_str(&format!(",\"{name}\":{}", json_string_literal(value)));
        }
        json.push('}');
        json
    }
}

/// Missing or malformed configuration leaves telemetry off. Every channel
/// defaults to disabled unless `insights.enabled: true` is explicitly supplied.
pub fn insights_config_from_bundle(bundle_paths: &BundlePaths) -> Option<InsightsConfig> {
    let build_json = fs::read_to_string(bundle_paths.resources_dir.join("build.json")).ok()?;
    let version_json = fs::read_to_string(bundle_paths.resources_dir.join("version.json")).ok()?;
    let app_info = insights_app_info_from_json(&version_json)?;
    let storage_path = PathBuf::from(Paths::resolve(&app_info).ok()?.user_data)
        .join("insights")
        .to_string_lossy()
        .into_owned();
    insights_config_from_json(&build_json, &version_json, storage_path)
}

fn insights_app_info_from_json(version_json: &str) -> Option<AppInfo> {
    let identifier = insights_json_string(version_json, "identifier")?;
    if identifier.is_empty() {
        return None;
    }
    Some(AppInfo {
        identifier,
        name: insights_json_string(version_json, "name").unwrap_or_else(|| "Electrobun".into()),
        channel: insights_json_string(version_json, "channel").unwrap_or_else(|| "dev".into()),
    })
}

fn insights_config_from_json(
    build_json: &str,
    version_json: &str,
    storage_path: String,
) -> Option<InsightsConfig> {
    let insights = insights_json_field(build_json, "insights")?;
    let app_id = insights_json_string(insights, "appId")?;
    let api_url = match insights_json_field(insights, "apiUrl") {
        None => DEFAULT_INSIGHTS_API_URL.into(),
        Some(value) => insights_decode_string(value)?,
    };
    if app_id.is_empty() || api_url.is_empty() {
        return None;
    }
    // Also validate version.json even when all optional fields are absent.
    insights_json_object_fields(version_json)?;
    let channel = insights_json_string(version_json, "channel").unwrap_or_else(|| "dev".into());
    let enabled = match insights_json_field(insights, "enabled") {
        Some("true") => true,
        Some("false") => false,
        None => false,
        _ => return None,
    };
    let update_authority = insights_json_string(version_json, "updateAuthority")
        .or_else(|| insights_json_string(build_json, "updateAuthority"))
        .unwrap_or_else(|| "direct".into());
    if !matches!(update_authority.as_str(), "direct" | "external" | "none") {
        return None;
    }
    Some(InsightsConfig {
        app_id,
        api_url,
        storage_path,
        enabled,
        channel,
        update_authority,
        version: insights_json_string(version_json, "version").unwrap_or_else(|| "0.0.0".into()),
        build_hash: insights_json_string(version_json, "hash").unwrap_or_default(),
        distribution: insights_json_string(version_json, "distribution")
            .or_else(|| insights_json_string(build_json, "distribution"))
            .unwrap_or_else(|| "direct".into()),
        ..InsightsConfig::default()
    })
}

// These readers deliberately inspect only direct object members. The older
// general SDK helpers search strings by key, which could enable collection
// from a nested `insights` example or read a nested `enabled` flag by mistake.
fn insights_json_field<'a>(source: &'a str, key: &str) -> Option<&'a str> {
    insights_json_object_fields(source)?
        .into_iter()
        .find_map(|(name, value)| if name == key { Some(value) } else { None })
}

fn insights_json_string(source: &str, key: &str) -> Option<String> {
    insights_decode_string(insights_json_field(source, key)?)
}

fn insights_json_object_fields(source: &str) -> Option<Vec<(String, &str)>> {
    json_object_fields_with_depth(source, 64)
}

fn json_object_fields_with_depth(source: &str, depth: usize) -> Option<Vec<(String, &str)>> {
    let source = source.trim();
    // Validate the complete object, including trailing members and values.
    if !source.starts_with('{') || insights_json_value_end(source, 0, depth)? != source.len() {
        return None;
    }
    let mut fields = Vec::new();
    let mut offset = 1;
    loop {
        offset = insights_skip_space(source, offset);
        if source.as_bytes().get(offset) == Some(&b'}') {
            return Some(fields);
        }
        let (key, end) = decoded_json_string(source, offset)?;
        if fields.iter().any(|(name, _)| name == &key) {
            return None;
        }
        offset = insights_skip_space(source, end) + 1; // Validated colon.
        offset = insights_skip_space(source, offset);
        let end = insights_json_value_end(source, offset, 64)?;
        fields.push((key, &source[offset..end]));
        offset = insights_skip_space(source, end);
        if source.as_bytes().get(offset) == Some(&b'}') {
            return Some(fields);
        }
        offset += 1; // Validated comma.
    }
}

fn insights_skip_space(source: &str, mut offset: usize) -> usize {
    while matches!(
        source.as_bytes().get(offset),
        Some(b' ' | b'\t' | b'\r' | b'\n')
    ) {
        offset += 1;
    }
    offset
}

fn insights_json_string_end(source: &str, start: usize) -> Option<usize> {
    decoded_json_string(source, start).map(|(_, end)| end)
}

fn decoded_json_string(source: &str, start: usize) -> Option<(String, usize)> {
    if source.as_bytes().get(start) != Some(&b'"') {
        return None;
    }
    let mut offset = start + 1;
    while let Some(&byte) = source.as_bytes().get(offset) {
        match byte {
            b'"' => {
                let end = offset + 1;
                return Some((insights_decode_string(&source[start..end])?, end));
            }
            b'\\' => {
                offset += 1;
                source.as_bytes().get(offset)?;
            }
            0..=31 => return None,
            _ => {}
        }
        offset += 1;
    }
    None
}

fn insights_decode_string(source: &str) -> Option<String> {
    let mut chars = source.strip_prefix('"')?.strip_suffix('"')?.chars();
    let mut result = String::new();
    while let Some(ch) = chars.next() {
        match ch {
            '"' | '\u{0000}'..='\u{001f}' => return None,
            '\\' => result.push(match chars.next()? {
                '"' => '"',
                '\\' => '\\',
                '/' => '/',
                'b' => '\u{0008}',
                'f' => '\u{000c}',
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                'u' => {
                    let mut code = 0u32;
                    for _ in 0..4 {
                        code = code * 16 + chars.next()?.to_digit(16)?;
                    }
                    if (0xd800..=0xdbff).contains(&code) {
                        if chars.next()? != '\\' || chars.next()? != 'u' {
                            return None;
                        }
                        let mut low = 0u32;
                        for _ in 0..4 {
                            low = low * 16 + chars.next()?.to_digit(16)?;
                        }
                        if !(0xdc00..=0xdfff).contains(&low) {
                            return None;
                        }
                        code = 0x10000 + ((code - 0xd800) << 10) + low - 0xdc00;
                    }
                    char::from_u32(code)?
                }
                _ => return None,
            }),
            _ => result.push(ch),
        }
    }
    Some(result)
}

fn insights_json_value_end(source: &str, start: usize, depth: usize) -> Option<usize> {
    let bytes = source.as_bytes();
    match *bytes.get(start)? {
        b'"' => insights_json_string_end(source, start),
        b'{' | b'[' => {
            let depth = depth.checked_sub(1)?;
            let object = bytes[start] == b'{';
            let close = if object { b'}' } else { b']' };
            let mut offset = insights_skip_space(source, start + 1);
            if bytes.get(offset) == Some(&close) {
                return Some(offset + 1);
            }
            loop {
                if object {
                    offset = insights_skip_space(source, insights_json_string_end(source, offset)?);
                    if bytes.get(offset) != Some(&b':') {
                        return None;
                    }
                    offset = insights_skip_space(source, offset + 1);
                }
                offset = insights_skip_space(
                    source,
                    insights_json_value_end(source, offset, depth)?,
                );
                if bytes.get(offset) == Some(&close) {
                    return Some(offset + 1);
                }
                if bytes.get(offset) != Some(&b',') {
                    return None;
                }
                offset = insights_skip_space(source, offset + 1);
            }
        }
        b't' if source[start..].starts_with("true") => Some(start + 4),
        b'f' if source[start..].starts_with("false") => Some(start + 5),
        b'n' if source[start..].starts_with("null") => Some(start + 4),
        b'-' | b'0'..=b'9' => {
            let mut offset = start;
            if bytes.get(offset) == Some(&b'-') {
                offset += 1;
            }
            match bytes.get(offset) {
                Some(b'0') => offset += 1,
                Some(b'1'..=b'9') => {
                    offset += 1;
                    while matches!(bytes.get(offset), Some(b'0'..=b'9')) {
                        offset += 1;
                    }
                }
                _ => return None,
            }
            if bytes.get(offset) == Some(&b'.') {
                offset += 1;
                let digit_start = offset;
                while matches!(bytes.get(offset), Some(b'0'..=b'9')) {
                    offset += 1;
                }
                if digit_start == offset {
                    return None;
                }
            }
            if matches!(bytes.get(offset), Some(b'e' | b'E')) {
                offset += 1;
                if matches!(bytes.get(offset), Some(b'+' | b'-')) {
                    offset += 1;
                }
                let digit_start = offset;
                while matches!(bytes.get(offset), Some(b'0'..=b'9')) {
                    offset += 1;
                }
                if digit_start == offset {
                    return None;
                }
            }
            Some(offset)
        }
        _ => None,
    }
}

/// Errors from Core's sidecar ABI. `WouldBlock` transfers no bytes. Retry
/// later when capacity is available. `Closed` on an output indicates EOF.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SidecarError {
    Unavailable,
    Denied,
    Cancelled,
    Failed,
    InvalidArgument,
    InvalidHandle,
    BufferTooSmall,
    WouldBlock,
    Closed,
    UnknownStatus(u32),
    InvalidResponse,
}

impl std::fmt::Display for SidecarError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(formatter, "sidecar operation failed ({self:?})")
    }
}

impl std::error::Error for SidecarError {}

fn sidecar_status(status: u32) -> Result<(), SidecarError> {
    use SidecarError::*;
    Err(match status {
        0 => return Ok(()),
        1 => Unavailable,
        2 => Denied,
        3 => Cancelled,
        4 => Failed,
        5 => InvalidArgument,
        6 => InvalidHandle,
        7 => BufferTooSmall,
        8 => WouldBlock,
        9 => Closed,
        other => UnknownStatus(other),
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u32)]
pub enum SidecarStream {
    Stdin = 0,
    Stdout = 1,
    Stderr = 2,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SidecarExit {
    Exited(u32),
    Signaled(u32),
    Stopped(u32),
    Unknown(u32),
}

fn sidecar_request(
    name: &str,
    args: &[&str],
    env: &[(&str, &str)],
) -> Result<String, SidecarError> {
    const LIMIT: usize = 64 * 1024;
    fn append(json: &mut String, value: &str) -> Result<(), SidecarError> {
        if value.len() > LIMIT.saturating_sub(json.len()) || value.contains('\0') {
            return Err(SidecarError::InvalidArgument);
        }
        json.push_str(&json_string_literal(value));
        Ok(())
    }

    if name.is_empty() || args.len() > 1024 || env.len() > 256 {
        return Err(SidecarError::InvalidArgument);
    }
    let mut json = String::from(r#"{"name":"#);
    append(&mut json, name)?;
    json.push_str(r#","args":["#);
    for (i, arg) in args.iter().enumerate() {
        if i != 0 {
            json.push(',');
        }
        append(&mut json, arg)?;
    }
    json.push_str(r#"],"env":{"#);
    for (i, &(key, value)) in env.iter().enumerate() {
        if key.is_empty()
            || env[..i]
                .iter()
                .any(|(old, _)| old.eq_ignore_ascii_case(key))
        {
            return Err(SidecarError::InvalidArgument);
        }
        if i != 0 {
            json.push(',');
        }
        append(&mut json, key)?;
        json.push(':');
        append(&mut json, value)?;
    }
    json.push_str("}}");
    if json.len() > LIMIT {
        return Err(SidecarError::InvalidArgument);
    }
    Ok(json)
}

type SidecarActionFn = unsafe extern "C" fn(u64) -> u32;

/// A running or exited named helper owned by this Core. Keep the owner on a
/// worker thread. Both [Self::release] and dropping it can block while Core
/// terminates the remaining process tree and joins its workers.
///
/// I/O never waits for pipe capacity. Handle partial transfers and schedule
/// a later retry on [SidecarError::WouldBlock]. Drain **both** outputs until
/// [SidecarError::Closed], including after exit, before releasing a child whose
/// final output matters. Waiting for exit alone can stall a full output pipe.
#[must_use = "dropping the handle terminates and releases the sidecar"]
pub struct Sidecar<'core> {
    _core: &'core Core,
    id: u64,
    ready: unsafe extern "C" fn(u64, u32) -> u32,
    read: unsafe extern "C" fn(u64, u32, *mut u8, u32, *mut u32) -> u32,
    write: unsafe extern "C" fn(u64, *const u8, u32, *mut u32) -> u32,
    close_input: SidecarActionFn,
    wait: unsafe extern "C" fn(u64, u32, *mut u32, *mut u32) -> u32,
    cancel: SidecarActionFn,
    release: SidecarActionFn,
}

impl Core {
    /// Worker threads only. Start a declared helper by name without a shell.
    /// Arguments and environment entries require explicit manifest permission.
    /// The UTF-8 JSON request must fit in 64 KiB.
    pub fn start_sidecar(
        &self,
        name: &str,
        args: &[&str],
        env: &[(&str, &str)],
    ) -> Result<Sidecar<'_>, SidecarError> {
        let request = sidecar_request(name, args, env)?;
        // Resolve every required operation before starting the child. This
        // keeps older Core builds usable and avoids symbol lookups per chunk.
        let missing = |_| SidecarError::Unavailable;
        let lib = &self._lib;
        let start: unsafe extern "C" fn(*const u8, u32, *mut u64) -> u32 =
            lib.symbol("electrobunSidecarStart").map_err(missing)?;
        let mut child = Sidecar {
            _core: self,
            id: 0,
            ready: lib.symbol("electrobunSidecarReady").map_err(missing)?,
            read: lib.symbol("electrobunSidecarRead").map_err(missing)?,
            write: lib.symbol("electrobunSidecarWrite").map_err(missing)?,
            close_input: lib.symbol("electrobunSidecarCloseInput").map_err(missing)?,
            wait: lib.symbol("electrobunSidecarWait").map_err(missing)?,
            cancel: lib.symbol("electrobunSidecarCancel").map_err(missing)?,
            release: lib.symbol("electrobunSidecarRelease").map_err(missing)?,
        };
        let mut id = 0;
        sidecar_status(unsafe { start(request.as_ptr(), request.len() as u32, &mut id) })?;
        if id == 0 {
            return Err(SidecarError::InvalidResponse);
        }
        child.id = id;
        Ok(child)
    }
}

impl Sidecar<'_> {
    /// Worker threads only. After [SidecarError::WouldBlock], wait for space
    /// on stdin or data on stdout/stderr. Readiness does not reserve bytes.
    /// Drain the outputs on separate workers so one quiet stream cannot stall
    /// the other. Cancellation and shutdown also wake blocked workers.
    pub fn wait_ready(&self, stream: SidecarStream) -> Result<(), SidecarError> {
        sidecar_status(unsafe { (self.ready)(self.id, stream as u32) })
    }

    fn read_output(&self, output: u32, buf: &mut [u8]) -> Result<usize, SidecarError> {
        let len = sidecar_length(buf.len())?;
        let mut used = 0;
        sidecar_status(unsafe { (self.read)(self.id, output, buf.as_mut_ptr(), len, &mut used) })?;
        sidecar_count(used, len)
    }

    pub fn read_stdout(&self, buf: &mut [u8]) -> Result<usize, SidecarError> {
        self.read_output(SidecarStream::Stdout as u32, buf)
    }

    pub fn read_stderr(&self, buf: &mut [u8]) -> Result<usize, SidecarError> {
        self.read_output(SidecarStream::Stderr as u32, buf)
    }

    /// Queue a prefix of `bytes` for stdin. Retry only the unconsumed suffix.
    pub fn write(&self, bytes: &[u8]) -> Result<usize, SidecarError> {
        let len = sidecar_length(bytes.len())?;
        let mut used = 0;
        sidecar_status(unsafe { (self.write)(self.id, bytes.as_ptr(), len, &mut used) })?;
        sidecar_count(used, len)
    }

    /// Request EOF after queued input is delivered.
    pub fn close_input(&self) -> Result<(), SidecarError> {
        sidecar_status(unsafe { (self.close_input)(self.id) })
    }

    /// Zero checks once. Positive timeouts are worker-only. A timeout returns
    /// [SidecarError::WouldBlock] without terminating the helper.
    pub fn wait(&self, timeout_ms: u32) -> Result<SidecarExit, SidecarError> {
        let (mut kind, mut code) = (0, 0);
        sidecar_status(unsafe { (self.wait)(self.id, timeout_ms, &mut kind, &mut code) })?;
        Ok(match kind {
            1 => SidecarExit::Exited(code),
            2 => SidecarExit::Signaled(code),
            3 => SidecarExit::Stopped(code),
            4 => SidecarExit::Unknown(code),
            _ => return Err(SidecarError::InvalidResponse),
        })
    }

    /// Force termination and discard buffered data without waiting for cleanup.
    pub fn cancel(&self) -> Result<(), SidecarError> {
        sidecar_status(unsafe { (self.cancel)(self.id) })
    }

    /// Worker threads only. Terminate any remaining processes, join and release.
    pub fn release(mut self) -> Result<(), SidecarError> {
        let id = mem::take(&mut self.id);
        sidecar_status(unsafe { (self.release)(id) })
    }
}

impl Drop for Sidecar<'_> {
    fn drop(&mut self) {
        if self.id != 0 {
            unsafe { (self.release)(self.id) };
        }
    }
}

fn sidecar_length(len: usize) -> Result<u32, SidecarError> {
    if len == 0 {
        return Err(SidecarError::InvalidArgument);
    }
    len.try_into().map_err(|_| SidecarError::InvalidArgument)
}

fn sidecar_count(used: u32, len: u32) -> Result<usize, SidecarError> {
    if used == 0 || used > len {
        return Err(SidecarError::InvalidResponse);
    }
    Ok(used as usize)
}

/// Updater failures are reported explicitly, including cores predating this API.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum UpdaterError {
    Unavailable(String),
    InvalidConfiguration(String),
    InvalidResponse(String),
    CoreFailure(String),
    Rejected {
        operation_id: Option<String>,
        message: String,
    },
}

impl std::fmt::Display for UpdaterError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Unavailable(message) => write!(formatter, "updater unavailable: {message}"),
            Self::InvalidConfiguration(message) => {
                write!(formatter, "invalid updater configuration: {message}")
            }
            Self::InvalidResponse(message) => {
                write!(formatter, "invalid updater response: {message}")
            }
            Self::CoreFailure(message) => write!(formatter, "updater failed: {message}"),
            Self::Rejected { message, .. } => {
                write!(formatter, "updater request rejected: {message}")
            }
        }
    }
}

impl std::error::Error for UpdaterError {}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct UpdaterManagedInfo {
    pub app_id: String,
    pub api_url: Option<String>,
    pub base_url: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LocalUpdateInfo {
    pub version: String,
    pub hash: String,
    pub base_url: String,
    pub channel: String,
    pub name: String,
    pub display_name: Option<String>,
    pub identifier: String,
    pub managed: Option<UpdaterManagedInfo>,
    pub update_authority: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct UpdateInfo {
    pub version: String,
    pub hash: String,
    pub update_available: bool,
    pub update_ready: bool,
    pub error: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum UpdaterOperationState {
    Idle,
    Queued,
    Running,
    AwaitingApproval,
    Completed,
    Failed,
    Cancelled,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct UpdaterApproval {
    pub id: String,
    pub prepared_hash: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct UpdaterOperation {
    pub operation_id: String,
    pub operation: String,
    pub state: UpdaterOperationState,
    pub error: Option<String>,
    pub update_info: Option<UpdateInfo>,
}

/// A snapshot of core-owned update work. Approval alone does not mean that the
/// application can quit: wait for `quit_ready` before normal event-loop teardown.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct UpdaterState {
    pub schema_version: u32,
    pub revision: u64,
    pub operation_id: Option<String>,
    pub operation: Option<String>,
    pub operation_state: UpdaterOperationState,
    pub local_info: LocalUpdateInfo,
    pub update_info: UpdateInfo,
    pub approval: Option<UpdaterApproval>,
    pub quit_ready: bool,
    pub channel_root: String,
    /// Bounded terminal operation history retained by the core.
    pub operations: Vec<UpdaterOperation>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct UpdaterRequestResult {
    pub schema_version: u32,
    pub accepted: bool,
    pub operation_id: Option<String>,
    pub error: Option<String>,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct UpdateStatusDetails {
    pub from_hash: Option<String>,
    pub to_hash: Option<String>,
    pub current_hash: Option<String>,
    pub latest_hash: Option<String>,
    pub patch_number: Option<u64>,
    pub total_patches_applied: Option<u64>,
    pub progress: Option<f64>,
    pub bytes_downloaded: Option<u64>,
    pub total_bytes: Option<u64>,
    pub used_patch_path: Option<bool>,
    pub error_message: Option<String>,
    pub url: Option<String>,
    pub zstd_path: Option<String>,
    pub exit_code: Option<i64>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct UpdaterEvent {
    pub sequence: u64,
    pub operation_id: Option<String>,
    /// Uses the same status names as the JavaScript updater.
    pub status: String,
    pub message: String,
    pub timestamp: i64,
    pub details: Option<UpdateStatusDetails>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct UpdaterEvents {
    pub schema_version: u32,
    pub entries: Vec<UpdaterEvent>,
    pub next_sequence: u64,
    pub oldest_sequence: u64,
    /// True when the caller's cursor predates the bounded event buffer.
    pub overflow: bool,
}

// The SDK remains a standalone, dependency-free Rust source file. These typed
// readers reuse the strict JSON tokenizer used for bundled service settings.
struct UpdaterJson<'a>(Vec<(String, &'a str)>);

impl<'a> UpdaterJson<'a> {
    fn new(source: &'a str) -> Result<Self, UpdaterError> {
        insights_json_object_fields(source)
            .map(Self)
            .ok_or_else(|| UpdaterError::InvalidResponse("expected a valid JSON object".into()))
    }

    fn get(&self, key: &str) -> Option<&'a str> {
        self.0
            .iter()
            .find_map(|(name, value)| (name == key).then_some(*value))
    }

    fn required(&self, key: &str) -> Result<&'a str, UpdaterError> {
        self.get(key).ok_or_else(|| Self::invalid(key))
    }

    fn invalid(key: &str) -> UpdaterError {
        UpdaterError::InvalidResponse(format!("missing or invalid {key}"))
    }

    fn string(&self, key: &str) -> Result<String, UpdaterError> {
        insights_decode_string(self.required(key)?).ok_or_else(|| Self::invalid(key))
    }

    fn optional_string(&self, key: &str) -> Result<Option<String>, UpdaterError> {
        self.optional(key, |source| {
            insights_decode_string(source).ok_or_else(|| Self::invalid(key))
        })
    }

    fn nullable_string(&self, key: &str) -> Result<Option<String>, UpdaterError> {
        self.required(key)?;
        self.optional_string(key)
    }

    fn nullable<T>(
        &self,
        key: &str,
        parse: impl FnOnce(&'a str) -> Result<T, UpdaterError>,
    ) -> Result<Option<T>, UpdaterError> {
        self.required(key)?;
        self.optional(key, parse)
    }

    fn boolean(&self, key: &str) -> Result<bool, UpdaterError> {
        match self.required(key)? {
            "true" => Ok(true),
            "false" => Ok(false),
            _ => Err(Self::invalid(key)),
        }
    }

    fn number<T: std::str::FromStr>(&self, key: &str) -> Result<T, UpdaterError> {
        self.required(key)?.parse().map_err(|_| Self::invalid(key))
    }

    fn optional_number<T: std::str::FromStr>(&self, key: &str) -> Result<Option<T>, UpdaterError> {
        self.optional(key, |source| source.parse().map_err(|_| Self::invalid(key)))
    }

    fn optional<T>(
        &self,
        key: &str,
        parse: impl FnOnce(&'a str) -> Result<T, UpdaterError>,
    ) -> Result<Option<T>, UpdaterError> {
        match self.get(key) {
            None | Some("null") => Ok(None),
            Some(source) => parse(source).map(Some),
        }
    }

    fn schema(&self) -> Result<u32, UpdaterError> {
        match self.number::<u32>("schemaVersion")? {
            1 => Ok(1),
            version => Err(UpdaterError::InvalidResponse(format!(
                "unsupported schemaVersion {version}"
            ))),
        }
    }

    fn array<T>(
        &self,
        key: &str,
        parse: impl Fn(&str) -> Result<T, UpdaterError>,
    ) -> Result<Vec<T>, UpdaterError> {
        let source = self.required(key)?;
        if !source.starts_with('[') {
            return Err(Self::invalid(key));
        }
        let mut values = Vec::new();
        let mut offset = 1;
        loop {
            offset = insights_skip_space(source, offset);
            if source.as_bytes().get(offset) == Some(&b']') {
                return Ok(values);
            }
            let end =
                insights_json_value_end(source, offset, 64).ok_or_else(|| Self::invalid(key))?;
            values.push(parse(&source[offset..end])?);
            offset = insights_skip_space(source, end);
            if source.as_bytes().get(offset) == Some(&b',') {
                offset += 1;
            }
        }
    }
}

impl LocalUpdateInfo {
    fn from_json(source: &str) -> Result<Self, UpdaterError> {
        let json = UpdaterJson::new(source)?;
        Ok(Self {
            version: json.string("version")?,
            hash: json.string("hash")?,
            base_url: json.string("baseUrl")?,
            channel: json.string("channel")?,
            name: json.string("name")?,
            display_name: json.optional_string("displayName")?,
            identifier: json.string("identifier")?,
            managed: json.optional("managed", |source| {
                let managed = UpdaterJson::new(source)?;
                Ok(UpdaterManagedInfo {
                    app_id: managed.string("appId")?,
                    api_url: managed.optional_string("apiUrl")?,
                    base_url: managed.optional_string("baseUrl")?,
                })
            })?,
            update_authority: json.optional_string("updateAuthority")?,
        })
    }
}

impl UpdateInfo {
    fn from_json(source: &str) -> Result<Self, UpdaterError> {
        let json = UpdaterJson::new(source)?;
        Ok(Self {
            version: json.string("version")?,
            hash: json.string("hash")?,
            update_available: json.boolean("updateAvailable")?,
            update_ready: json.boolean("updateReady")?,
            error: json.string("error")?,
        })
    }
}

impl UpdaterOperationState {
    fn parse(state: &str) -> Result<Self, UpdaterError> {
        match state {
            "idle" => Ok(Self::Idle),
            "queued" => Ok(Self::Queued),
            "running" => Ok(Self::Running),
            "awaitingApproval" => Ok(Self::AwaitingApproval),
            "completed" => Ok(Self::Completed),
            "failed" => Ok(Self::Failed),
            "cancelled" => Ok(Self::Cancelled),
            _ => Err(UpdaterError::InvalidResponse(format!(
                "unknown operation state {state}"
            ))),
        }
    }
}

impl UpdaterState {
    fn from_json(source: &str) -> Result<Self, UpdaterError> {
        let json = UpdaterJson::new(source)?;
        Ok(Self {
            schema_version: json.schema()?,
            revision: json.number("revision")?,
            operation_id: json.nullable_string("operationId")?,
            operation: json.nullable_string("operation")?,
            operation_state: UpdaterOperationState::parse(&json.string("operationState")?)?,
            local_info: LocalUpdateInfo::from_json(json.required("localInfo")?)?,
            update_info: UpdateInfo::from_json(json.required("updateInfo")?)?,
            approval: json.nullable("approval", |source| {
                let approval = UpdaterJson::new(source)?;
                Ok(UpdaterApproval {
                    id: approval.string("id")?,
                    prepared_hash: approval.string("preparedHash")?,
                })
            })?,
            quit_ready: json.boolean("quitReady")?,
            channel_root: json.string("channelRoot")?,
            operations: json.array("operations", |source| {
                let operation = UpdaterJson::new(source)?;
                Ok(UpdaterOperation {
                    operation_id: operation.string("operationId")?,
                    operation: operation.string("operation")?,
                    state: UpdaterOperationState::parse(&operation.string("state")?)?,
                    error: operation.nullable_string("error")?,
                    update_info: operation.nullable("updateInfo", UpdateInfo::from_json)?,
                })
            })?,
        })
    }
}

impl UpdaterRequestResult {
    fn from_json(source: &str) -> Result<Self, UpdaterError> {
        let json = UpdaterJson::new(source)?;
        let result = Self {
            schema_version: json.schema()?,
            accepted: json.boolean("accepted")?,
            operation_id: json.nullable_string("operationId")?,
            error: json.nullable_string("error")?,
        };
        if !result.accepted {
            return Err(UpdaterError::Rejected {
                operation_id: result.operation_id,
                message: result
                    .error
                    .unwrap_or_else(|| "core rejected the request".into()),
            });
        }
        if result.operation_id.as_deref().is_none_or(str::is_empty) || result.error.is_some() {
            return Err(UpdaterError::InvalidResponse(
                "accepted request has no operation ID or contains an error".into(),
            ));
        }
        Ok(result)
    }
}

impl UpdateStatusDetails {
    fn from_json(source: &str) -> Result<Self, UpdaterError> {
        let json = UpdaterJson::new(source)?;
        let progress: Option<f64> = json.optional_number("progress")?;
        if progress.is_some_and(|value| !value.is_finite()) {
            return Err(UpdaterJson::invalid("progress"));
        }
        Ok(Self {
            from_hash: json.optional_string("fromHash")?,
            to_hash: json.optional_string("toHash")?,
            current_hash: json.optional_string("currentHash")?,
            latest_hash: json.optional_string("latestHash")?,
            patch_number: json.optional_number("patchNumber")?,
            total_patches_applied: json.optional_number("totalPatchesApplied")?,
            progress,
            bytes_downloaded: json.optional_number("bytesDownloaded")?,
            total_bytes: json.optional_number("totalBytes")?,
            used_patch_path: json.optional("usedPatchPath", |source| match source {
                "true" => Ok(true),
                "false" => Ok(false),
                _ => Err(UpdaterJson::invalid("usedPatchPath")),
            })?,
            error_message: json.optional_string("errorMessage")?,
            url: json.optional_string("url")?,
            zstd_path: json.optional_string("zstdPath")?,
            exit_code: json.optional_number("exitCode")?,
        })
    }
}

impl UpdaterEvents {
    fn from_json(source: &str) -> Result<Self, UpdaterError> {
        let json = UpdaterJson::new(source)?;
        Ok(Self {
            schema_version: json.schema()?,
            next_sequence: json.number("nextSequence")?,
            oldest_sequence: json.number("oldestSequence")?,
            overflow: json.boolean("overflow")?,
            entries: json.array("entries", |source| {
                let event = UpdaterJson::new(source)?;
                Ok(UpdaterEvent {
                    sequence: event.number("sequence")?,
                    operation_id: event.optional_string("operationId")?,
                    status: event.string("status")?,
                    message: event.string("message")?,
                    timestamp: event.number("timestamp")?,
                    details: event.optional("details", UpdateStatusDetails::from_json)?,
                })
            })?,
        })
    }
}

enum UpdaterRequest<'a> {
    Check,
    Download,
    RequestApply,
    ApproveApply {
        operation_id: &'a str,
        approval_id: &'a str,
        approved: bool,
    },
    Reconcile,
    Cancel {
        operation_id: &'a str,
    },
}

impl UpdaterRequest<'_> {
    fn to_json(&self) -> String {
        match self {
            Self::ApproveApply { operation_id, approval_id, approved } => format!(
                "{{\"schemaVersion\":1,\"action\":\"approveApply\",\"operationId\":{},\"approvalId\":{},\"approved\":{approved}}}",
                json_string_literal(operation_id), json_string_literal(approval_id),
            ),
            Self::Cancel { operation_id } => format!(
                "{{\"schemaVersion\":1,\"action\":\"cancel\",\"operationId\":{}}}", json_string_literal(operation_id),
            ),
            action => {
                let name = match action {
                    Self::Check => "check",
                    Self::Download => "download",
                    Self::RequestApply => "requestApply",
                    Self::Reconcile => "reconcile",
                    _ => unreachable!(),
                };
                format!("{{\"schemaVersion\":1,\"action\":\"{name}\"}}")
            }
        }
    }
}

type UpdaterConfigureFn = unsafe extern "C" fn(*const c_char) -> bool;
type UpdaterRequestFn = unsafe extern "C" fn(*const c_char) -> *mut c_char;
type UpdaterGetStateFn = unsafe extern "C" fn() -> *mut c_char;
type UpdaterGetEventsFn = unsafe extern "C" fn(u64, u32) -> *mut c_char;
type UpdaterShutdownFn = unsafe extern "C" fn();

#[derive(Default)]
struct UpdaterSymbols {
    configure: Option<UpdaterConfigureFn>,
    request: Option<UpdaterRequestFn>,
    get_state: Option<UpdaterGetStateFn>,
    get_events: Option<UpdaterGetEventsFn>,
    shutdown: Option<UpdaterShutdownFn>,
}

impl UpdaterSymbols {
    fn load(lib: &dynlib::DynamicLibrary) -> Self {
        Self {
            configure: lib.symbol("updaterConfigure").ok(),
            request: lib.symbol("updaterRequest").ok(),
            get_state: lib.symbol("updaterGetState").ok(),
            get_events: lib.symbol("updaterGetEvents").ok(),
            shutdown: lib.symbol("updaterShutdown").ok(),
        }
    }

    fn available(&self) -> Result<(), UpdaterError> {
        for (present, name) in [
            (self.configure.is_some(), "updaterConfigure"),
            (self.request.is_some(), "updaterRequest"),
            (self.get_state.is_some(), "updaterGetState"),
            (self.get_events.is_some(), "updaterGetEvents"),
            (self.shutdown.is_some(), "updaterShutdown"),
        ] {
            if !present {
                return Err(UpdaterError::Unavailable(format!(
                    "loaded core is missing {name}"
                )));
            }
        }
        Ok(())
    }
}

struct UpdaterLifecycle {
    bundle_paths: BundlePaths,
    configured: bool,
}

struct UpdaterBinding {
    symbols: UpdaterSymbols,
    // Serializes lazy configuration, API calls and shutdown. The core owns the
    // asynchronous worker; this mutex never waits for operation completion.
    lifecycle: Mutex<UpdaterLifecycle>,
}

impl UpdaterBinding {
    fn new(symbols: UpdaterSymbols, paths: &BundlePaths) -> Self {
        Self {
            symbols,
            lifecycle: Mutex::new(UpdaterLifecycle {
                bundle_paths: BundlePaths {
                    exe_dir: paths.exe_dir.clone(),
                    resources_dir: paths.resources_dir.clone(),
                },
                configured: false,
            }),
        }
    }

    fn configuration_json(paths: &BundlePaths) -> Result<CString, UpdaterError> {
        let exe_dir = paths
            .exe_dir
            .to_str()
            .ok_or_else(|| UpdaterError::InvalidConfiguration("exeDir is not UTF-8".into()))?;
        let resources_dir = paths.resources_dir.to_str().ok_or_else(|| {
            UpdaterError::InvalidConfiguration("resourcesDir is not UTF-8".into())
        })?;
        let json = format!(
            "{{\"schemaVersion\":1,\"exeDir\":{},\"resourcesDir\":{}}}",
            json_string_literal(exe_dir),
            json_string_literal(resources_dir)
        );
        CString::new(json).map_err(|error| UpdaterError::InvalidConfiguration(error.to_string()))
    }

    fn configure_locked(
        &self,
        lifecycle: &mut UpdaterLifecycle,
        paths: &BundlePaths,
        last_error: LastErrorFn,
    ) -> Result<(), UpdaterError> {
        self.symbols.available()?;
        let json = Self::configuration_json(paths)?;
        if !unsafe { (self.symbols.configure.unwrap())(json.as_ptr()) } {
            return Err(Self::core_error(last_error, "updater configuration failed"));
        }
        lifecycle.bundle_paths = BundlePaths {
            exe_dir: paths.exe_dir.clone(),
            resources_dir: paths.resources_dir.clone(),
        };
        lifecycle.configured = true;
        Ok(())
    }

    fn configure(&self, paths: &BundlePaths, last_error: LastErrorFn) -> Result<(), UpdaterError> {
        let mut lifecycle = self
            .lifecycle
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        self.configure_locked(&mut lifecycle, paths, last_error)
    }

    fn ensure_configured(
        &self,
        lifecycle: &mut UpdaterLifecycle,
        last_error: LastErrorFn,
    ) -> Result<(), UpdaterError> {
        self.symbols.available()?;
        if !lifecycle.configured {
            let paths = BundlePaths {
                exe_dir: lifecycle.bundle_paths.exe_dir.clone(),
                resources_dir: lifecycle.bundle_paths.resources_dir.clone(),
            };
            self.configure_locked(lifecycle, &paths, last_error)?;
        }
        Ok(())
    }

    fn core_error(last_error: LastErrorFn, fallback: &str) -> UpdaterError {
        let message = c_string_to_string(unsafe { last_error() });
        UpdaterError::CoreFailure(if message.is_empty() {
            fallback.into()
        } else {
            message
        })
    }

    fn take_string(
        value: *mut c_char,
        free: FreeCoreStringFn,
        last_error: LastErrorFn,
    ) -> Result<String, UpdaterError> {
        if value.is_null() {
            return Err(Self::core_error(
                last_error,
                "core returned a null updater response",
            ));
        }
        let result = unsafe { CStr::from_ptr(value) }
            .to_str()
            .map(str::to_owned)
            .map_err(|_| UpdaterError::InvalidResponse("core returned non-UTF-8 JSON".into()));
        // Return ownership even when validation or decoding fails.
        unsafe { free(value) };
        result
    }

    fn request(
        &self,
        request: UpdaterRequest<'_>,
        free: FreeCoreStringFn,
        last_error: LastErrorFn,
    ) -> Result<UpdaterRequestResult, UpdaterError> {
        let mut lifecycle = self
            .lifecycle
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        self.ensure_configured(&mut lifecycle, last_error)?;
        let json = CString::new(request.to_json())
            .map_err(|error| UpdaterError::InvalidConfiguration(error.to_string()))?;
        let response = unsafe { (self.symbols.request.unwrap())(json.as_ptr()) };
        UpdaterRequestResult::from_json(&Self::take_string(response, free, last_error)?)
    }

    fn state(
        &self,
        free: FreeCoreStringFn,
        last_error: LastErrorFn,
    ) -> Result<UpdaterState, UpdaterError> {
        let mut lifecycle = self
            .lifecycle
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        self.ensure_configured(&mut lifecycle, last_error)?;
        let response = unsafe { (self.symbols.get_state.unwrap())() };
        UpdaterState::from_json(&Self::take_string(response, free, last_error)?)
    }

    fn events(
        &self,
        after: u64,
        limit: u32,
        free: FreeCoreStringFn,
        last_error: LastErrorFn,
    ) -> Result<UpdaterEvents, UpdaterError> {
        let mut lifecycle = self
            .lifecycle
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        self.ensure_configured(&mut lifecycle, last_error)?;
        let response = unsafe { (self.symbols.get_events.unwrap())(after, limit) };
        UpdaterEvents::from_json(&Self::take_string(response, free, last_error)?)
    }

    fn shutdown(&self) -> Result<(), UpdaterError> {
        self.symbols.available()?;
        let mut lifecycle = self
            .lifecycle
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        unsafe { (self.symbols.shutdown.unwrap())() };
        lifecycle.configured = false;
        Ok(())
    }

    fn shutdown_if_configured(&self) {
        let mut lifecycle = self
            .lifecycle
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        if lifecycle.configured {
            if let Some(shutdown) = self.symbols.shutdown {
                unsafe { shutdown() };
            }
            lifecycle.configured = false;
        }
    }
}

type InsightsConfigureFn = unsafe extern "C" fn(*const c_char) -> bool;
type InsightsTrackFn = unsafe extern "C" fn(*const c_char, *const c_char) -> bool;
type InsightsIdentifyFn = unsafe extern "C" fn(*const c_char);
type InsightsActionFn = unsafe extern "C" fn();
type InsightsSetEnabledFn = unsafe extern "C" fn(bool);
type InsightsGetInstallationIdFn = unsafe extern "C" fn() -> *mut c_char;

#[derive(Default)]
struct InstallationSymbols {
    configure: Option<InsightsConfigureFn>,
    installation_id: Option<InsightsGetInstallationIdFn>,
}

impl InstallationSymbols {
    fn load(lib: &dynlib::DynamicLibrary) -> Self {
        Self {
            configure: lib.symbol("installationConfigure").ok(),
            installation_id: lib.symbol("getInstallationId").ok(),
        }
    }

    fn configure(&self, config: &InstallationConfig) -> Result<bool, String> {
        let Some(configure) = self.configure else {
            return Ok(false);
        };
        let json = to_c_string(&config.to_json(), "Installation configuration")?;
        Ok(unsafe { configure(json.as_ptr()) })
    }

    fn get_id(&self, free: FreeCoreStringFn) -> Option<String> {
        let value = unsafe { (self.installation_id?)() };
        if value.is_null() {
            return None;
        }
        let result = c_string_to_string(value);
        unsafe { free(value) };
        if result.is_empty() { None } else { Some(result) }
    }
}

#[derive(Default)]
struct InsightsSymbols {
    configure: Option<InsightsConfigureFn>,
    track: Option<InsightsTrackFn>,
    identify: Option<InsightsIdentifyFn>,
    reset: Option<InsightsActionFn>,
    set_enabled: Option<InsightsSetEnabledFn>,
    installation_id: Option<InsightsGetInstallationIdFn>,
    flush: Option<InsightsActionFn>,
    shutdown: Option<InsightsActionFn>,
}

impl InsightsSymbols {
    fn load(lib: &dynlib::DynamicLibrary) -> Self {
        Self {
            configure: lib.symbol("insightsConfigure").ok(),
            track: lib.symbol("insightsTrack").ok(),
            identify: lib.symbol("insightsIdentify").ok(),
            reset: lib.symbol("insightsReset").ok(),
            set_enabled: lib.symbol("insightsSetEnabled").ok(),
            installation_id: lib.symbol("insightsGetInstallationId").ok(),
            flush: lib.symbol("insightsFlush").ok(),
            shutdown: lib.symbol("insightsShutdown").ok(),
        }
    }
}

type LastErrorFn = unsafe extern "C" fn() -> *const c_char;
type RunMainThreadFn =
    unsafe extern "C" fn(*const c_char, *const c_char, *const c_char, c_int) -> c_int;
type SetWebviewHostTransportEnabledFn = unsafe extern "C" fn(bool) -> bool;
type ConfigureWebviewRuntimeFn = unsafe extern "C" fn(u32, *const c_char, *const c_char) -> bool;
type GetWindowStyleFn = unsafe extern "C" fn(
    bool,
    bool,
    bool,
    bool,
    bool,
    bool,
    bool,
    bool,
    bool,
    bool,
    bool,
    bool,
) -> u32;
type CreateWindowFn = unsafe extern "C" fn(
    f64,
    f64,
    f64,
    f64,
    u32,
    *const c_char,
    bool,
    *const c_char,
    bool,
    bool,
    bool,
    f64,
    f64,
    Option<WindowCloseHandler>,
    Option<WindowMoveHandler>,
    Option<WindowResizeHandler>,
    Option<WindowFocusHandler>,
    Option<WindowBlurHandler>,
    Option<WindowKeyHandler>,
    Option<WindowShouldCloseHandler>,
) -> u32;
type CreateWebviewFn = unsafe extern "C" fn(
    u32,
    u32,
    *const c_char,
    *const c_char,
    f64,
    f64,
    f64,
    f64,
    bool,
    *const c_char,
    Option<DecideNavigationHandler>,
    Option<WebviewEventHandler>,
    Option<WebviewPostMessageHandler>,
    Option<WebviewPostMessageHandler>,
    Option<WebviewPostMessageHandler>,
    *const c_char,
    *const c_char,
    *const c_char,
    bool,
    bool,
    bool,
    bool,
) -> u32;
type SetNextWebviewAllowedProtocolsFn = unsafe extern "C" fn(bool, bool);
type CreateWGPUViewFn = unsafe extern "C" fn(u32, f64, f64, f64, f64, bool, bool, bool) -> u32;
type SetWindowTitleFn = unsafe extern "C" fn(u32, *const c_char);
type MinimizeWindowFn = unsafe extern "C" fn(u32);
type RestoreWindowFn = unsafe extern "C" fn(u32);
type IsWindowMinimizedFn = unsafe extern "C" fn(u32) -> bool;
type MaximizeWindowFn = unsafe extern "C" fn(u32);
type UnmaximizeWindowFn = unsafe extern "C" fn(u32);
type IsWindowMaximizedFn = unsafe extern "C" fn(u32) -> bool;
type SetWindowFullScreenFn = unsafe extern "C" fn(u32, bool);
type IsWindowFullScreenFn = unsafe extern "C" fn(u32) -> bool;
type SetWindowAlwaysOnTopFn = unsafe extern "C" fn(u32, bool);
type IsWindowAlwaysOnTopFn = unsafe extern "C" fn(u32) -> bool;
type SetWindowVisibleOnAllWorkspacesFn = unsafe extern "C" fn(u32, bool);
type IsWindowVisibleOnAllWorkspacesFn = unsafe extern "C" fn(u32) -> bool;
type ShowWindowFn = unsafe extern "C" fn(u32, bool);
type ActivateWindowFn = unsafe extern "C" fn(u32);
type HideWindowFn = unsafe extern "C" fn(u32);
type IsWindowVisibleFn = unsafe extern "C" fn(u32) -> bool;
type SetWindowButtonPositionFn = unsafe extern "C" fn(u32, f64, f64);
type GetWindowButtonPositionFn = unsafe extern "C" fn(u32, *mut f64, *mut f64);
type SetWindowPositionFn = unsafe extern "C" fn(u32, f64, f64);
type CenterWindowFn = unsafe extern "C" fn(u32);
type SetWindowSizeFn = unsafe extern "C" fn(u32, f64, f64);
type SetWindowFrameFn = unsafe extern "C" fn(u32, f64, f64, f64, f64);
type GetWindowFrameFn = unsafe extern "C" fn(u32, *mut f64, *mut f64, *mut f64, *mut f64);
type CloseWindowFn = unsafe extern "C" fn(u32);
type RequestWindowCloseFn = unsafe extern "C" fn(u32);
type ResizeWebviewFn = unsafe extern "C" fn(u32, f64, f64, f64, f64, *const c_char);
type LoadURLInWebViewFn = unsafe extern "C" fn(u32, *const c_char);
type LoadHTMLInWebViewFn = unsafe extern "C" fn(u32, *const c_char);
type WebviewCanGoBackFn = unsafe extern "C" fn(u32) -> bool;
type WebviewCanGoForwardFn = unsafe extern "C" fn(u32) -> bool;
type WebviewGoBackFn = unsafe extern "C" fn(u32);
type WebviewGoForwardFn = unsafe extern "C" fn(u32);
type WebviewReloadFn = unsafe extern "C" fn(u32);
type WebviewRemoveFn = unsafe extern "C" fn(u32);
type SetWebviewHTMLContentFn = unsafe extern "C" fn(u32, *const c_char);
type WebviewSetTransparentFn = unsafe extern "C" fn(u32, bool);
type WebviewSetPassthroughFn = unsafe extern "C" fn(u32, bool);
type WebviewSetHiddenFn = unsafe extern "C" fn(u32, bool);
type WebviewSetSpellCheckFn = unsafe extern "C" fn(u32, bool) -> bool;
type SetWebviewNavigationRulesFn = unsafe extern "C" fn(u32, *const c_char);
type WebviewFindInPageFn = unsafe extern "C" fn(u32, *const c_char, bool, bool);
type WebviewStopFindFn = unsafe extern "C" fn(u32);
type WebviewOpenDevToolsFn = unsafe extern "C" fn(u32);
type WebviewCloseDevToolsFn = unsafe extern "C" fn(u32);
type WebviewToggleDevToolsFn = unsafe extern "C" fn(u32);
type WebviewSetPageZoomFn = unsafe extern "C" fn(u32, f64);
type WebviewGetPageZoomFn = unsafe extern "C" fn(u32) -> f64;
type SendInternalMessageToWebviewFn = unsafe extern "C" fn(u32, *const c_char) -> bool;
type SetWGPUViewFrameFn = unsafe extern "C" fn(u32, f64, f64, f64, f64);
type ResizeWGPUViewFn = unsafe extern "C" fn(u32, f64, f64, f64, f64, *const c_char);
type SetWGPUViewTransparentFn = unsafe extern "C" fn(u32, bool);
type SetWGPUViewPassthroughFn = unsafe extern "C" fn(u32, bool);
type SetWGPUViewHiddenFn = unsafe extern "C" fn(u32, bool);
type RemoveWGPUViewFn = unsafe extern "C" fn(u32);
type GetWGPUViewPointerFn = unsafe extern "C" fn(u32) -> *mut c_void;
type GetWGPUViewNativeHandleFn = unsafe extern "C" fn(u32) -> *mut c_void;
type RunWGPUViewTestFn = unsafe extern "C" fn(u32);
type ToggleWGPUViewTestShaderFn = unsafe extern "C" fn(u32);
type SendHostMessageToWebviewViaTransportFn = unsafe extern "C" fn(u32, *const c_char) -> bool;
type PopNextQueuedHostMessageFn = unsafe extern "C" fn(*mut u32) -> *mut c_char;
type FreeCoreStringFn = unsafe extern "C" fn(*mut c_char);
type EvaluateJavaScriptWithNoCompletionFn = unsafe extern "C" fn(u32, *const c_char);
type CreateTrayFn = unsafe extern "C" fn(
    *const c_char,
    *const c_char,
    bool,
    u32,
    u32,
    Option<StatusItemHandler>,
) -> u32;
type ShowTrayFn = unsafe extern "C" fn(u32) -> bool;
type HideTrayFn = unsafe extern "C" fn(u32);
type SetTrayTitleFn = unsafe extern "C" fn(u32, *const c_char);
type RemoveTrayFn = unsafe extern "C" fn(u32);
type GetTrayBoundsFn = unsafe extern "C" fn(u32) -> *const c_char;
type SetDockIconVisibleFn = unsafe extern "C" fn(bool);
type IsDockIconVisibleFn = unsafe extern "C" fn() -> bool;
type GetPrimaryDisplayFn = unsafe extern "C" fn() -> *mut c_char;
type GetAllDisplaysFn = unsafe extern "C" fn() -> *mut c_char;
type GetCursorScreenPointFn = unsafe extern "C" fn() -> *mut c_char;
type CaptureScreenRegionFn = unsafe extern "C" fn(f64, f64, u32, u32, *mut u8, u64) -> bool;
type MoveToTrashFn = unsafe extern "C" fn(*const c_char) -> bool;
type ShowItemInFolderFn = unsafe extern "C" fn(*const c_char);
type OpenExternalFn = unsafe extern "C" fn(*const c_char) -> bool;
type OpenPathFn = unsafe extern "C" fn(*const c_char) -> bool;
type ShowNotificationFn = unsafe extern "C" fn(*const c_char, *const c_char, *const c_char, bool);
type ClipboardReadTextFn = unsafe extern "C" fn() -> *mut c_char;
type ClipboardWriteTextFn = unsafe extern "C" fn(*const c_char);
type ClipboardClearFn = unsafe extern "C" fn();
type ClipboardAvailableFormatsFn = unsafe extern "C" fn() -> *mut c_char;
type SetApplicationMenuFn = unsafe extern "C" fn(*const c_char, Option<StatusItemHandler>);
type ShowContextMenuFn = unsafe extern "C" fn(*const c_char, Option<StatusItemHandler>);
type OpenFileDialogFn =
    unsafe extern "C" fn(*const c_char, *const c_char, c_int, c_int, c_int) -> *mut c_char;
type ShowMessageBoxFn = unsafe extern "C" fn(
    *const c_char,
    *const c_char,
    *const c_char,
    *const c_char,
    *const c_char,
    c_int,
    c_int,
) -> c_int;
type SetGlobalShortcutCallbackFn = unsafe extern "C" fn(Option<GlobalShortcutHandler>);
type RegisterGlobalShortcutFn = unsafe extern "C" fn(*const c_char) -> bool;
type UnregisterGlobalShortcutFn = unsafe extern "C" fn(*const c_char) -> bool;
type UnregisterAllGlobalShortcutsFn = unsafe extern "C" fn();
type IsGlobalShortcutRegisteredFn = unsafe extern "C" fn(*const c_char) -> bool;
type SessionGetCookiesFn = unsafe extern "C" fn(*const c_char, *const c_char) -> *mut c_char;
type SessionSetCookieFn = unsafe extern "C" fn(*const c_char, *const c_char) -> bool;
type SessionRemoveCookieFn =
    unsafe extern "C" fn(*const c_char, *const c_char, *const c_char) -> bool;
type SessionClearCookiesFn = unsafe extern "C" fn(*const c_char);
type SessionClearStorageDataFn = unsafe extern "C" fn(*const c_char, *const c_char);
type SetURLOpenHandlerFn = unsafe extern "C" fn(Option<URLOpenHandler>);
type SetAppReopenHandlerFn = unsafe extern "C" fn(Option<AppReopenHandler>);
type SetQuitRequestedHandlerFn = unsafe extern "C" fn(Option<QuitRequestedHandler>);
type SetExitOnLastWindowClosedFn = unsafe extern "C" fn(bool);
type StopEventLoopFn = unsafe extern "C" fn();
type WaitForShutdownCompleteFn = unsafe extern "C" fn(c_int);
type ForceExitFn = unsafe extern "C" fn(c_int);
type WgpuCreateSurfaceForViewFn = unsafe extern "C" fn(*mut c_void, *mut c_void) -> *mut c_void;
type WgpuCreateAdapterDeviceMainThreadFn =
    unsafe extern "C" fn(*mut c_void, *mut c_void, *mut c_void);
type WgpuSurfaceConfigureMainThreadFn = unsafe extern "C" fn(*mut c_void, *mut c_void);
type WgpuSurfaceGetCurrentTextureMainThreadFn = unsafe extern "C" fn(*mut c_void, *mut c_void);
type WgpuSurfacePresentMainThreadFn = unsafe extern "C" fn(*mut c_void) -> c_int;

struct Symbols {
    last_error: LastErrorFn,
    run_main_thread: RunMainThreadFn,
    configure_webview_runtime: ConfigureWebviewRuntimeFn,
    set_webview_host_transport_enabled: SetWebviewHostTransportEnabledFn,
    get_window_style: GetWindowStyleFn,
    create_window: CreateWindowFn,
    create_webview: CreateWebviewFn,
    set_next_webview_allowed_protocols: SetNextWebviewAllowedProtocolsFn,
    create_wgpu_view: CreateWGPUViewFn,
    set_window_title: SetWindowTitleFn,
    minimize_window: MinimizeWindowFn,
    restore_window: RestoreWindowFn,
    is_window_minimized: IsWindowMinimizedFn,
    maximize_window: MaximizeWindowFn,
    unmaximize_window: UnmaximizeWindowFn,
    is_window_maximized: IsWindowMaximizedFn,
    set_window_full_screen: SetWindowFullScreenFn,
    is_window_full_screen: IsWindowFullScreenFn,
    set_window_always_on_top: SetWindowAlwaysOnTopFn,
    is_window_always_on_top: IsWindowAlwaysOnTopFn,
    set_window_visible_on_all_workspaces: SetWindowVisibleOnAllWorkspacesFn,
    is_window_visible_on_all_workspaces: IsWindowVisibleOnAllWorkspacesFn,
    show_window: ShowWindowFn,
    activate_window: ActivateWindowFn,
    hide_window: HideWindowFn,
    is_window_visible: IsWindowVisibleFn,
    set_window_button_position: SetWindowButtonPositionFn,
    get_window_button_position: GetWindowButtonPositionFn,
    set_window_position: SetWindowPositionFn,
    center_window: CenterWindowFn,
    set_window_size: SetWindowSizeFn,
    set_window_frame: SetWindowFrameFn,
    get_window_frame: GetWindowFrameFn,
    close_window: CloseWindowFn,
    request_window_close: RequestWindowCloseFn,
    resize_webview: ResizeWebviewFn,
    load_url_in_webview: LoadURLInWebViewFn,
    load_html_in_webview: LoadHTMLInWebViewFn,
    webview_can_go_back: WebviewCanGoBackFn,
    webview_can_go_forward: WebviewCanGoForwardFn,
    webview_go_back: WebviewGoBackFn,
    webview_go_forward: WebviewGoForwardFn,
    webview_reload: WebviewReloadFn,
    webview_remove: WebviewRemoveFn,
    set_webview_html_content: SetWebviewHTMLContentFn,
    webview_set_transparent: WebviewSetTransparentFn,
    webview_set_passthrough: WebviewSetPassthroughFn,
    webview_set_hidden: WebviewSetHiddenFn,
    webview_set_spell_check: WebviewSetSpellCheckFn,
    set_webview_navigation_rules: SetWebviewNavigationRulesFn,
    webview_find_in_page: WebviewFindInPageFn,
    webview_stop_find: WebviewStopFindFn,
    webview_open_devtools: WebviewOpenDevToolsFn,
    webview_close_devtools: WebviewCloseDevToolsFn,
    webview_toggle_devtools: WebviewToggleDevToolsFn,
    webview_set_page_zoom: WebviewSetPageZoomFn,
    webview_get_page_zoom: WebviewGetPageZoomFn,
    send_internal_message_to_webview: SendInternalMessageToWebviewFn,
    set_wgpu_view_frame: SetWGPUViewFrameFn,
    resize_wgpu_view: ResizeWGPUViewFn,
    set_wgpu_view_transparent: SetWGPUViewTransparentFn,
    set_wgpu_view_passthrough: SetWGPUViewPassthroughFn,
    set_wgpu_view_hidden: SetWGPUViewHiddenFn,
    remove_wgpu_view: RemoveWGPUViewFn,
    get_wgpu_view_pointer: GetWGPUViewPointerFn,
    get_wgpu_view_native_handle: GetWGPUViewNativeHandleFn,
    run_wgpu_view_test: RunWGPUViewTestFn,
    toggle_wgpu_view_test_shader: ToggleWGPUViewTestShaderFn,
    send_host_message_to_webview_via_transport: SendHostMessageToWebviewViaTransportFn,
    pop_next_queued_host_message: PopNextQueuedHostMessageFn,
    free_core_string: FreeCoreStringFn,
    evaluate_javascript_with_no_completion: EvaluateJavaScriptWithNoCompletionFn,
    create_tray: CreateTrayFn,
    show_tray: ShowTrayFn,
    hide_tray: HideTrayFn,
    set_tray_title: SetTrayTitleFn,
    remove_tray: RemoveTrayFn,
    get_tray_bounds: GetTrayBoundsFn,
    set_dock_icon_visible: SetDockIconVisibleFn,
    is_dock_icon_visible: IsDockIconVisibleFn,
    get_primary_display: GetPrimaryDisplayFn,
    get_all_displays: GetAllDisplaysFn,
    get_cursor_screen_point: GetCursorScreenPointFn,
    capture_screen_region: CaptureScreenRegionFn,
    move_to_trash: MoveToTrashFn,
    show_item_in_folder: ShowItemInFolderFn,
    open_external: OpenExternalFn,
    open_path: OpenPathFn,
    show_notification: ShowNotificationFn,
    clipboard_read_text: ClipboardReadTextFn,
    clipboard_write_text: ClipboardWriteTextFn,
    clipboard_clear: ClipboardClearFn,
    clipboard_available_formats: ClipboardAvailableFormatsFn,
    set_application_menu: SetApplicationMenuFn,
    show_context_menu: ShowContextMenuFn,
    open_file_dialog: OpenFileDialogFn,
    show_message_box: ShowMessageBoxFn,
    set_global_shortcut_callback: SetGlobalShortcutCallbackFn,
    register_global_shortcut: RegisterGlobalShortcutFn,
    unregister_global_shortcut: UnregisterGlobalShortcutFn,
    unregister_all_global_shortcuts: UnregisterAllGlobalShortcutsFn,
    is_global_shortcut_registered: IsGlobalShortcutRegisteredFn,
    session_get_cookies: SessionGetCookiesFn,
    session_set_cookie: SessionSetCookieFn,
    session_remove_cookie: SessionRemoveCookieFn,
    session_clear_cookies: SessionClearCookiesFn,
    session_clear_storage_data: SessionClearStorageDataFn,
    set_url_open_handler: SetURLOpenHandlerFn,
    set_app_reopen_handler: SetAppReopenHandlerFn,
    set_quit_requested_handler: SetQuitRequestedHandlerFn,
    set_exit_on_last_window_closed: SetExitOnLastWindowClosedFn,
    stop_event_loop: StopEventLoopFn,
    wait_for_shutdown_complete: WaitForShutdownCompleteFn,
    force_exit: ForceExitFn,
    wgpu_create_surface_for_view: WgpuCreateSurfaceForViewFn,
    wgpu_create_adapter_device_main_thread: WgpuCreateAdapterDeviceMainThreadFn,
    wgpu_surface_configure_main_thread: WgpuSurfaceConfigureMainThreadFn,
    wgpu_surface_get_current_texture_main_thread: WgpuSurfaceGetCurrentTextureMainThreadFn,
    wgpu_surface_present_main_thread: WgpuSurfacePresentMainThreadFn,
}

const MAX_CLIPBOARD_PNG: usize = 16 << 20;
const PNG_SIGNATURE: &[u8] = b"\x89PNG\r\n\x1a\n";

type ListWindowIdsFn = unsafe extern "C" fn(*mut u32, u32, *mut u32) -> u32;
type SetNotificationHandlerFn = unsafe extern "C" fn(Option<NotificationHandler>) -> bool;

// The C callback has no context pointer. Native menus can retain a callback
// while open, and Windows can dispatch a click from another thread after
// removeTray. Route only to live trays and never hold the lock across user code.
struct TrayRegistration {
    owner: usize,
    id: u32,
    handler: Option<StatusItemHandler>,
    click: Option<TrayClickHandler>,
    updating_click: bool,
}

static NEXT_TRAY_OWNER: AtomicUsize = AtomicUsize::new(1);
static TRAY_HANDLERS: Mutex<Vec<TrayRegistration>> = Mutex::new(Vec::new());

extern "C" fn tray_callback(id: u32, action: *const c_char) {
    let handler = TRAY_HANDLERS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .iter()
        .find(|tray| tray.id == id)
        .and_then(|tray| tray.handler);
    if let Some(handler) = handler {
        handler(id, action);
    }
}

pub struct Core {
    _lib: dynlib::DynamicLibrary,
    symbols: Symbols,
    installation: InstallationSymbols,
    insights: InsightsSymbols,
    insights_configured: AtomicBool,
    lifecycle_read: std::sync::OnceLock<Result<ReadWebviewJsonFn, DesktopError>>,
    lifecycle_unregister: Mutex<Option<SetLifecycleWakeFn>>,
    launch: Mutex<LaunchState>,
    notification_unregister: Mutex<Option<SetNotificationHandlerFn>>,
    power_client: std::sync::OnceLock<Box<PowerClient>>,
    inhibitors: std::sync::OnceLock<Result<Inhibitors, DesktopError>>,
    appearance_unregister: Mutex<Option<SetAppearanceFn>>,
    display_unregister: Mutex<Option<SetDisplayChangeFn>>,
    drop_targets: Mutex<std::collections::HashMap<u32, Option<SetFileDropFn>>>,
    tray_owner: usize,
    updater: UpdaterBinding,
}

unsafe impl Send for Core {}
unsafe impl Sync for Core {}

impl Core {
    pub fn load() -> Result<Self, String> {
        Self::load_bundle(resolve_bundle_paths()?)
    }

    fn load_bundle(bundle_paths: BundlePaths) -> Result<Self, String> {
        let lib_path = bundle_paths.exe_dir.join(core_library_name());
        let lib = dynlib::DynamicLibrary::open(&lib_path)?;

        let symbols = Symbols {
            last_error: lib.symbol("electrobun_core_last_error")?,
            run_main_thread: lib.symbol("electrobun_core_run_main_thread")?,
            configure_webview_runtime: lib.symbol("configureWebviewRuntime")?,
            set_webview_host_transport_enabled: lib.symbol("setWebviewHostTransportEnabled")?,
            get_window_style: lib.symbol("getWindowStyle")?,
            create_window: lib.symbol("createWindow")?,
            create_webview: lib.symbol("createWebview")?,
            set_next_webview_allowed_protocols: lib.symbol("setNextWebviewAllowedProtocols")?,
            create_wgpu_view: lib.symbol("createWGPUView")?,
            set_window_title: lib.symbol("setWindowTitle")?,
            minimize_window: lib.symbol("minimizeWindow")?,
            restore_window: lib.symbol("restoreWindow")?,
            is_window_minimized: lib.symbol("isWindowMinimized")?,
            maximize_window: lib.symbol("maximizeWindow")?,
            unmaximize_window: lib.symbol("unmaximizeWindow")?,
            is_window_maximized: lib.symbol("isWindowMaximized")?,
            set_window_full_screen: lib.symbol("setWindowFullScreen")?,
            is_window_full_screen: lib.symbol("isWindowFullScreen")?,
            set_window_always_on_top: lib.symbol("setWindowAlwaysOnTop")?,
            is_window_always_on_top: lib.symbol("isWindowAlwaysOnTop")?,
            set_window_visible_on_all_workspaces: lib.symbol("setWindowVisibleOnAllWorkspaces")?,
            is_window_visible_on_all_workspaces: lib.symbol("isWindowVisibleOnAllWorkspaces")?,
            show_window: lib.symbol("showWindow")?,
            activate_window: lib.symbol("activateWindow")?,
            hide_window: lib.symbol("hideWindow")?,
            is_window_visible: lib.symbol("isWindowVisible")?,
            set_window_button_position: lib.symbol("setWindowButtonPosition")?,
            get_window_button_position: lib.symbol("getWindowButtonPosition")?,
            set_window_position: lib.symbol("setWindowPosition")?,
            center_window: lib.symbol("centerWindow")?,
            set_window_size: lib.symbol("setWindowSize")?,
            set_window_frame: lib.symbol("setWindowFrame")?,
            get_window_frame: lib.symbol("getWindowFrame")?,
            close_window: lib.symbol("closeWindow")?,
            request_window_close: lib.symbol("requestWindowClose")?,
            resize_webview: lib.symbol("resizeWebview")?,
            load_url_in_webview: lib.symbol("loadURLInWebView")?,
            load_html_in_webview: lib.symbol("loadHTMLInWebView")?,
            webview_can_go_back: lib.symbol("webviewCanGoBack")?,
            webview_can_go_forward: lib.symbol("webviewCanGoForward")?,
            webview_go_back: lib.symbol("webviewGoBack")?,
            webview_go_forward: lib.symbol("webviewGoForward")?,
            webview_reload: lib.symbol("webviewReload")?,
            webview_remove: lib.symbol("webviewRemove")?,
            set_webview_html_content: lib.symbol("setWebviewHTMLContent")?,
            webview_set_transparent: lib.symbol("webviewSetTransparent")?,
            webview_set_passthrough: lib.symbol("webviewSetPassthrough")?,
            webview_set_hidden: lib.symbol("webviewSetHidden")?,
            webview_set_spell_check: lib.symbol("webviewSetSpellCheck")?,
            set_webview_navigation_rules: lib.symbol("setWebviewNavigationRules")?,
            webview_find_in_page: lib.symbol("webviewFindInPage")?,
            webview_stop_find: lib.symbol("webviewStopFind")?,
            webview_open_devtools: lib.symbol("webviewOpenDevTools")?,
            webview_close_devtools: lib.symbol("webviewCloseDevTools")?,
            webview_toggle_devtools: lib.symbol("webviewToggleDevTools")?,
            webview_set_page_zoom: lib.symbol("webviewSetPageZoom")?,
            webview_get_page_zoom: lib.symbol("webviewGetPageZoom")?,
            send_internal_message_to_webview: lib.symbol("sendInternalMessageToWebview")?,
            set_wgpu_view_frame: lib.symbol("setWGPUViewFrame")?,
            resize_wgpu_view: lib.symbol("resizeWGPUView")?,
            set_wgpu_view_transparent: lib.symbol("setWGPUViewTransparent")?,
            set_wgpu_view_passthrough: lib.symbol("setWGPUViewPassthrough")?,
            set_wgpu_view_hidden: lib.symbol("setWGPUViewHidden")?,
            remove_wgpu_view: lib.symbol("removeWGPUView")?,
            get_wgpu_view_pointer: lib.symbol("getWGPUViewPointer")?,
            get_wgpu_view_native_handle: lib.symbol("getWGPUViewNativeHandle")?,
            run_wgpu_view_test: lib.symbol("runWGPUViewTest")?,
            toggle_wgpu_view_test_shader: lib.symbol("toggleWGPUViewTestShader")?,
            send_host_message_to_webview_via_transport: lib
                .symbol("sendHostMessageToWebviewViaTransport")?,
            pop_next_queued_host_message: lib.symbol("popNextQueuedHostMessage")?,
            free_core_string: lib.symbol("freeCoreString")?,
            evaluate_javascript_with_no_completion: lib
                .symbol("evaluateJavaScriptWithNoCompletion")?,
            create_tray: lib.symbol("createTray")?,
            show_tray: lib.symbol("showTray")?,
            hide_tray: lib.symbol("hideTray")?,
            set_tray_title: lib.symbol("setTrayTitle")?,
            remove_tray: lib.symbol("removeTray")?,
            get_tray_bounds: lib.symbol("getTrayBounds")?,
            set_dock_icon_visible: lib.symbol("setDockIconVisible")?,
            is_dock_icon_visible: lib.symbol("isDockIconVisible")?,
            get_primary_display: lib.symbol("getPrimaryDisplay")?,
            get_all_displays: lib.symbol("getAllDisplays")?,
            get_cursor_screen_point: lib.symbol("getCursorScreenPoint")?,
            capture_screen_region: lib.symbol("captureScreenRegion")?,
            move_to_trash: lib.symbol("moveToTrash")?,
            show_item_in_folder: lib.symbol("showItemInFolder")?,
            open_external: lib.symbol("openExternal")?,
            open_path: lib.symbol("openPath")?,
            show_notification: lib.symbol("showNotification")?,
            clipboard_read_text: lib.symbol("clipboardReadText")?,
            clipboard_write_text: lib.symbol("clipboardWriteText")?,
            clipboard_clear: lib.symbol("clipboardClear")?,
            clipboard_available_formats: lib.symbol("clipboardAvailableFormats")?,
            set_application_menu: lib.symbol("setApplicationMenu")?,
            show_context_menu: lib.symbol("showContextMenu")?,
            open_file_dialog: lib.symbol("openFileDialog")?,
            show_message_box: lib.symbol("showMessageBox")?,
            set_global_shortcut_callback: lib.symbol("setGlobalShortcutCallback")?,
            register_global_shortcut: lib.symbol("registerGlobalShortcut")?,
            unregister_global_shortcut: lib.symbol("unregisterGlobalShortcut")?,
            unregister_all_global_shortcuts: lib.symbol("unregisterAllGlobalShortcuts")?,
            is_global_shortcut_registered: lib.symbol("isGlobalShortcutRegistered")?,
            session_get_cookies: lib.symbol("sessionGetCookies")?,
            session_set_cookie: lib.symbol("sessionSetCookie")?,
            session_remove_cookie: lib.symbol("sessionRemoveCookie")?,
            session_clear_cookies: lib.symbol("sessionClearCookies")?,
            session_clear_storage_data: lib.symbol("sessionClearStorageData")?,
            set_url_open_handler: lib.symbol("setURLOpenHandler")?,
            set_app_reopen_handler: lib.symbol("setAppReopenHandler")?,
            set_quit_requested_handler: lib.symbol("setQuitRequestedHandler")?,
            set_exit_on_last_window_closed: lib.symbol("setExitOnLastWindowClosed")?,
            stop_event_loop: lib.symbol("stopEventLoop")?,
            wait_for_shutdown_complete: lib.symbol("waitForShutdownComplete")?,
            force_exit: lib.symbol("forceExit")?,
            wgpu_create_surface_for_view: lib.symbol("wgpuCreateSurfaceForView")?,
            wgpu_create_adapter_device_main_thread: lib
                .symbol("wgpuCreateAdapterDeviceMainThread")?,
            wgpu_surface_configure_main_thread: lib.symbol("wgpuSurfaceConfigureMainThread")?,
            wgpu_surface_get_current_texture_main_thread: lib
                .symbol("wgpuSurfaceGetCurrentTextureMainThread")?,
            wgpu_surface_present_main_thread: lib.symbol("wgpuSurfacePresentMainThread")?,
        };

        // Honour the app's `runtime.exitOnLastWindowClosed` setting, which the
        // JS SDK applies at startup too. The core only acts on it when a
        // quit-requested handler is registered, so install one as well.
        unsafe {
            (symbols.set_exit_on_last_window_closed)(exit_on_last_window_closed_from_build_config(
                &bundle_paths,
            ));
        }
        QUIT_REQUESTED_STOP_EVENT_LOOP
            .store(symbols.stop_event_loop as *mut c_void, Ordering::Release);
        QUIT_REQUESTED_USER_HANDLER.store(ptr::null_mut(), Ordering::Release);
        unsafe {
            (symbols.set_quit_requested_handler)(Some(quit_requested_trampoline));
        }

        let installation = InstallationSymbols::load(&lib);
        let insights = InsightsSymbols::load(&lib);
        // Loading the SDK does not configure or request an update. The core
        // resolves bundle metadata only when the updater is first used.
        let updater = UpdaterBinding::new(UpdaterSymbols::load(&lib), &bundle_paths);
        let core = Self {
            _lib: lib,
            symbols,
            installation,
            insights,
            lifecycle_read: std::sync::OnceLock::new(),
            lifecycle_unregister: Mutex::new(None),
            launch: Mutex::new(LaunchState::default()),
            notification_unregister: Mutex::new(None),
            power_client: std::sync::OnceLock::new(),
            inhibitors: std::sync::OnceLock::new(),
            appearance_unregister: Mutex::new(None),
            display_unregister: Mutex::new(None),
            drop_targets: Mutex::default(),
            tray_owner: NEXT_TRAY_OWNER.fetch_add(1, Ordering::Relaxed),
            insights_configured: AtomicBool::new(false),
            updater,
        };
        if let Some(config) = installation_config_from_bundle(&bundle_paths) {
            // Identity is local and independent of the Insights background worker.
            let _ = core.installation_configure(&config);
            if let Some(config) = insights_config_from_bundle(&bundle_paths) {
                // Analytics initialization must never prevent the app from opening.
                let _ = core.insights_configure(&config);
            }
        }
        Ok(core)
    }

    /// Configures the updater from bundle directories. The core reads all
    /// metadata and owns installation identity. This does not check the network.
    /// Other updater methods lazily configure the current bundle if needed.
    /// The updater is process-wide; use one application Core handle.
    pub fn updater_configure(&self, bundle_paths: &BundlePaths) -> Result<(), UpdaterError> {
        self.updater
            .configure(bundle_paths, self.symbols.last_error)
    }

    pub fn updater_local_info(&self) -> Result<LocalUpdateInfo, UpdaterError> {
        Ok(self.updater_state()?.local_info)
    }

    /// Queues an asynchronous check. Poll state or events for completion.
    pub fn updater_check(&self) -> Result<UpdaterRequestResult, UpdaterError> {
        self.updater_request(UpdaterRequest::Check)
    }

    /// Queues preparation of the update selected by the core.
    pub fn updater_download(&self) -> Result<UpdaterRequestResult, UpdaterError> {
        self.updater_request(UpdaterRequest::Download)
    }

    /// Requests an approval token for a prepared update. This never quits.
    /// Run the app's normal quit policy before approving, then wait for
    /// `updater_state()?.quit_ready` before stopping the event loop.
    pub fn updater_request_apply(&self) -> Result<UpdaterRequestResult, UpdaterError> {
        self.updater_request(UpdaterRequest::RequestApply)
    }

    /// Approves or vetoes the exact operation and approval token returned by
    /// the core. Approval is asynchronous and does not itself mean quit-ready.
    pub fn updater_approve_apply(
        &self,
        operation_id: &str,
        approval_id: &str,
        approved: bool,
    ) -> Result<UpdaterRequestResult, UpdaterError> {
        self.updater_request(UpdaterRequest::ApproveApply {
            operation_id,
            approval_id,
            approved,
        })
    }

    /// Reconciles the previous apply result through the core.
    pub fn updater_reconcile(&self) -> Result<UpdaterRequestResult, UpdaterError> {
        self.updater_request(UpdaterRequest::Reconcile)
    }

    pub fn updater_cancel(&self, operation_id: &str) -> Result<UpdaterRequestResult, UpdaterError> {
        self.updater_request(UpdaterRequest::Cancel { operation_id })
    }

    pub fn updater_state(&self) -> Result<UpdaterState, UpdaterError> {
        self.updater
            .state(self.symbols.free_core_string, self.symbols.last_error)
    }

    /// Reads the bounded event stream. Pass `next_sequence` unchanged as the
    /// next `after` cursor. Start at zero; inspect `overflow` for missed events.
    pub fn updater_events(&self, after: u64, limit: u32) -> Result<UpdaterEvents, UpdaterError> {
        self.updater.events(
            after,
            limit,
            self.symbols.free_core_string,
            self.symbols.last_error,
        )
    }

    /// Stops and joins core updater work. Also called before Core unloads.
    /// Calling another updater method afterwards configures the worker again.
    pub fn updater_shutdown(&self) -> Result<(), UpdaterError> {
        self.updater.shutdown()
    }

    fn updater_request(
        &self,
        request: UpdaterRequest<'_>,
    ) -> Result<UpdaterRequestResult, UpdaterError> {
        self.updater.request(
            request,
            self.symbols.free_core_string,
            self.symbols.last_error,
        )
    }

    /// Configures only the persisted installation identity, without telemetry.
    /// Normal bundled apps are configured automatically by `Core::load`.
    pub fn installation_configure(&self, config: &InstallationConfig) -> Result<bool, String> {
        self.installation.configure(config)
    }

    /// Shared app/profile installation ID. This works with Insights disabled.
    /// Applications may display it in About, Help, or their own settings UI.
    pub fn installation_id(&self) -> Option<String> {
        self.installation.get_id(self.symbols.free_core_string)
    }

    /// Configures the native worker without waiting for a network request.
    /// Returns false when the loaded core does not provide Insights.
    pub fn insights_configure(&self, config: &InsightsConfig) -> Result<bool, String> {
        let Some(configure) = self.insights.configure else {
            return Ok(false);
        };
        // Starting a worker is unsafe if this core cannot stop it before unload.
        if self.insights.shutdown.is_none() {
            return Ok(false);
        }
        let json = to_c_string(&config.to_json(), "Insights configuration")?;
        let configured = unsafe { configure(json.as_ptr()) };
        if configured {
            self.insights_configured.store(true, Ordering::Release);
        }
        Ok(configured)
    }

    /// Enqueues a custom event. `properties_json` must be a JSON object; the
    /// native core validates and bounds it. False means the event was not queued.
    pub fn insights_track(&self, name: &str, properties_json: &str) -> Result<bool, String> {
        let Some(track) = self.insights.track else {
            return Ok(false);
        };
        let name = to_c_string(name, "Insights event name")?;
        let properties = to_c_string(properties_json, "Insights event properties")?;
        Ok(unsafe { track(name.as_ptr(), properties.as_ptr()) })
    }

    /// Associates subsequent custom events with an application-defined opaque user ID.
    /// None clears the association without changing historical events.
    /// Neither operation changes the app session or its duration.
    pub fn insights_identify(&self, user_id: Option<&str>) -> Result<(), String> {
        let Some(identify) = self.insights.identify else {
            return Ok(());
        };
        let user_id = user_id
            .map(|value| to_c_string(value, "Insights user ID"))
            .transpose()?;
        unsafe { identify(user_id.as_ref().map_or(ptr::null(), |value| value.as_ptr())) };
        Ok(())
    }

    /// Clears the user association. The native core owns installation identity.
    pub fn insights_reset(&self) {
        if let Some(reset) = self.insights.reset {
            unsafe { reset() };
        }
    }

    pub fn insights_set_enabled(&self, enabled: bool) {
        if let Some(set_enabled) = self.insights.set_enabled {
            unsafe { set_enabled(enabled) };
        }
    }

    /// Returns the app/profile-scoped random installation ID, when configured.
    pub fn insights_installation_id(&self) -> Option<String> {
        let installation_id = self.insights.installation_id?;
        let value = unsafe { installation_id() };
        if value.is_null() {
            return None;
        }
        let result = c_string_to_string(value);
        unsafe { (self.symbols.free_core_string)(value) };
        if result.is_empty() {
            None
        } else {
            Some(result)
        }
    }

    /// Requests a background send; this does not wait for network availability.
    pub fn insights_flush(&self) {
        if let Some(flush) = self.insights.flush {
            unsafe { flush() };
        }
    }

    /// Stops the native worker before unloading the core. Queued events remain
    /// on disk for the next launch; shutdown does not force a network delivery.
    pub fn insights_shutdown(&self) {
        if self.insights_configured.swap(false, Ordering::AcqRel) {
            if let Some(shutdown) = self.insights.shutdown {
                unsafe { shutdown() };
            }
        }
    }

    /// Configure the app-wide socket policy before loading any WebViews.
    pub fn set_webview_host_transport_enabled(&self, enabled: bool) -> Result<(), String> {
        if unsafe { (self.symbols.set_webview_host_transport_enabled)(enabled) } {
            Ok(())
        } else {
            Err(self.last_error())
        }
    }

    pub fn configure_webview_runtime_from_executable_dir(
        &self,
        bundle_paths: &BundlePaths,
        rpc_port: u32,
    ) -> Result<(), String> {
        self.set_webview_host_transport_enabled(webview_host_transport_enabled_from_build_config(bundle_paths)?)?;
        let full_path = bundle_paths.resources_dir.join("preload-full.js");
        let sandboxed_path = bundle_paths.resources_dir.join("preload-sandboxed.js");
        let full_preload = fs::read_to_string(&full_path)
            .map_err(|err| format!("failed to read {}: {err}", full_path.display()))?;
        let sandboxed_preload = fs::read_to_string(&sandboxed_path)
            .map_err(|err| format!("failed to read {}: {err}", sandboxed_path.display()))?;
        let full_preload = to_c_string(&full_preload, "preload-full.js")?;
        let sandboxed_preload = to_c_string(&sandboxed_preload, "preload-sandboxed.js")?;

        let ok = unsafe {
            (self.symbols.configure_webview_runtime)(
                rpc_port,
                full_preload.as_ptr(),
                sandboxed_preload.as_ptr(),
            )
        };
        if !ok {
            return Err(self.last_error());
        }
        Ok(())
    }

    pub fn create_window(&self, options: WindowOptions<'_>) -> Result<u32, String> {
        let title = to_c_string(options.title, "window title")?;
        let title_bar_style = to_c_string(options.title_bar_style, "title bar style")?;
        let style = &options.style;

        let style_mask = unsafe {
            (self.symbols.get_window_style)(
                style.borderless,
                style.titled,
                style.closable,
                style.miniaturizable,
                style.resizable,
                style.unified_title_and_toolbar,
                style.full_screen,
                style.full_size_content_view,
                style.utility_window,
                style.doc_modal_window,
                style.nonactivating_panel,
                style.hud_window,
            )
        };

        let window_id = unsafe {
            (self.symbols.create_window)(
                options.frame.x,
                options.frame.y,
                options.frame.width,
                options.frame.height,
                style_mask,
                title_bar_style.as_ptr(),
                options.transparent,
                title.as_ptr(),
                options.hidden,
                options.activate,
                options.centered,
                options.traffic_light_offset.x,
                options.traffic_light_offset.y,
                options.callbacks.close,
                options.callbacks.move_handler,
                options.callbacks.resize,
                options.callbacks.focus,
                options.callbacks.blur,
                options.callbacks.key,
                options.callbacks.should_close,
            )
        };

        if window_id == 0 {
            return Err(self.last_error());
        }
        Ok(window_id)
    }

    pub fn set_window_title(&self, window_id: u32, title: &str) -> Result<(), String> {
        let title = to_c_string(title, "window title")?;
        unsafe {
            (self.symbols.set_window_title)(window_id, title.as_ptr());
        }
        self.ensure_last_call_succeeded()
    }

    pub fn minimize_window(&self, window_id: u32) -> Result<(), String> {
        unsafe {
            (self.symbols.minimize_window)(window_id);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn restore_window(&self, window_id: u32) -> Result<(), String> {
        unsafe {
            (self.symbols.restore_window)(window_id);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn is_window_minimized(&self, window_id: u32) -> bool {
        unsafe { (self.symbols.is_window_minimized)(window_id) }
    }

    pub fn maximize_window(&self, window_id: u32) -> Result<(), String> {
        unsafe {
            (self.symbols.maximize_window)(window_id);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn unmaximize_window(&self, window_id: u32) -> Result<(), String> {
        unsafe {
            (self.symbols.unmaximize_window)(window_id);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn is_window_maximized(&self, window_id: u32) -> bool {
        unsafe { (self.symbols.is_window_maximized)(window_id) }
    }

    pub fn set_window_full_screen(&self, window_id: u32, full_screen: bool) -> Result<(), String> {
        unsafe {
            (self.symbols.set_window_full_screen)(window_id, full_screen);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn is_window_full_screen(&self, window_id: u32) -> bool {
        unsafe { (self.symbols.is_window_full_screen)(window_id) }
    }

    pub fn set_window_always_on_top(
        &self,
        window_id: u32,
        always_on_top: bool,
    ) -> Result<(), String> {
        unsafe {
            (self.symbols.set_window_always_on_top)(window_id, always_on_top);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn is_window_always_on_top(&self, window_id: u32) -> bool {
        unsafe { (self.symbols.is_window_always_on_top)(window_id) }
    }

    pub fn set_window_visible_on_all_workspaces(
        &self,
        window_id: u32,
        visible: bool,
    ) -> Result<(), String> {
        unsafe {
            (self.symbols.set_window_visible_on_all_workspaces)(window_id, visible);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn is_window_visible_on_all_workspaces(&self, window_id: u32) -> bool {
        unsafe { (self.symbols.is_window_visible_on_all_workspaces)(window_id) }
    }

    pub fn show_window(&self, window_id: u32, activate: bool) -> Result<(), String> {
        unsafe {
            (self.symbols.show_window)(window_id, activate);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn activate_window(&self, window_id: u32) -> Result<(), String> {
        unsafe {
            (self.symbols.activate_window)(window_id);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn hide_window(&self, window_id: u32) -> Result<(), String> {
        unsafe {
            (self.symbols.hide_window)(window_id);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn is_window_visible(&self, window_id: u32) -> bool {
        unsafe { (self.symbols.is_window_visible)(window_id) }
    }

    pub fn set_window_button_position(&self, window_id: u32, x: f64, y: f64) -> Result<(), String> {
        unsafe {
            (self.symbols.set_window_button_position)(window_id, x, y);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn get_window_button_position(&self, window_id: u32) -> Result<Point, String> {
        let mut x = 0.0;
        let mut y = 0.0;
        unsafe {
            (self.symbols.get_window_button_position)(window_id, &mut x, &mut y);
        }
        self.ensure_last_call_succeeded()?;
        Ok(Point { x, y })
    }

    pub fn set_window_position(&self, window_id: u32, x: f64, y: f64) -> Result<(), String> {
        unsafe {
            (self.symbols.set_window_position)(window_id, x, y);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn center_window(&self, window_id: u32) -> Result<(), String> {
        unsafe {
            (self.symbols.center_window)(window_id);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn set_window_size(&self, window_id: u32, width: f64, height: f64) -> Result<(), String> {
        unsafe {
            (self.symbols.set_window_size)(window_id, width, height);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn set_window_frame(&self, window_id: u32, frame: Rect) -> Result<(), String> {
        unsafe {
            (self.symbols.set_window_frame)(window_id, frame.x, frame.y, frame.width, frame.height);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn get_window_frame(&self, window_id: u32) -> Result<Rect, String> {
        let mut x = 0.0;
        let mut y = 0.0;
        let mut width = 0.0;
        let mut height = 0.0;
        unsafe {
            (self.symbols.get_window_frame)(
                window_id,
                &mut x as *mut f64,
                &mut y as *mut f64,
                &mut width as *mut f64,
                &mut height as *mut f64,
            );
        }
        self.ensure_last_call_succeeded()?;
        Ok(Rect::new(x, y, width, height))
    }

    /// Change size constraints in logical content units, excluding window
    /// decorations. Zero clears the corresponding limit. Values must be
    /// finite and in 0..=1,000,000. Active minima cannot exceed maxima.
    pub fn set_window_content_limits(
        &self,
        window_id: u32,
        min_width: f64,
        min_height: f64,
        max_width: f64,
        max_height: f64,
    ) -> Result<(), DesktopError> {
        let set: unsafe extern "C" fn(u32, f64, f64, f64, f64) -> u32 =
            self.desktop_symbol("electrobunSetWindowContentLimits")?;
        desktop_status(
            unsafe { set(window_id, min_width, min_height, max_width, max_height) },
            0,
        )
    }

    /// Enable or disable interactive resizing of a live window.
    pub fn set_window_resizable(&self, window_id: u32, enabled: bool) -> Result<(), DesktopError> {
        let set: unsafe extern "C" fn(u32, bool) -> u32 =
            self.desktop_symbol("electrobunSetWindowResizable")?;
        desktop_status(unsafe { set(window_id, enabled) }, 0)
    }

    /// Set ownership, optionally making the child modal. Pass parent ID 0
    /// and modal=false to detach. A conflicting modal child returns WouldBlock.
    pub fn set_window_parent(
        &self,
        child_id: u32,
        parent_id: u32,
        modal: bool,
    ) -> Result<(), DesktopError> {
        let set: unsafe extern "C" fn(u32, u32, bool) -> u32 =
            self.desktop_symbol("electrobunSetWindowParent")?;
        desktop_status(unsafe { set(child_id, parent_id, modal) }, 0)
    }

    /// Window-local content area in logical pixels, excluding decorations.
    pub fn get_window_content_bounds(&self, window_id: u32) -> Result<Rect, String> {
        let size: unsafe extern "C" fn(u32, *mut f64, *mut f64) =
            self._lib.symbol("getWindowContentSize")?;
        let (mut width, mut height) = (0.0, 0.0);
        unsafe { size(window_id, &mut width, &mut height) };
        if !(width.is_finite() && height.is_finite() && width > 0.0 && height > 0.0) {
            return Err(format!(
                "window {window_id} has no available content bounds"
            ));
        }
        Ok(Rect::new(0.0, 0.0, width, height))
    }

    /// Ascending snapshot of borrowed Core window IDs. A window can close immediately after this call.
    pub fn list_window_ids(&self) -> Result<Vec<u32>, String> {
        let list: ListWindowIdsFn = self._lib.symbol("electrobunListWindowIds")?;
        // Most apps need one registry lock. Bound retries if windows keep opening.
        const BUFFER_TOO_SMALL: u32 = 7;
        let mut ids = vec![0; 8];
        for _ in 0..4 {
            let mut count = 0;
            let status = unsafe { list(ids.as_mut_ptr(), ids.len() as u32, &mut count) };
            let count = count as usize;
            match status {
                0 if count <= ids.len() => {
                    ids.truncate(count);
                    return Ok(ids);
                }
                BUFFER_TOO_SMALL if count > ids.len() => {
                    ids.try_reserve_exact(count - ids.len())
                        .map_err(|err| err.to_string())?;
                    ids.resize(count, 0);
                }
                _ => return Err(format!("electrobunListWindowIds returned status {status}")),
            }
        }
        Err("window list changed repeatedly during enumeration".into())
    }

    fn lifecycle_reader(&self) -> Result<ReadWebviewJsonFn, DesktopError> {
        *self
            .lifecycle_read
            .get_or_init(|| self.desktop_symbol("electrobunReadWebviewLifecycleEvent"))
    }

    /// Subscribe once before creating views. Changing the handler or passing
    /// None to detach clears the backlog. A wake may arrive before creation
    /// returns. Older cores return Unavailable without using page events.
    pub fn set_webview_lifecycle_wake_handler(
        &self,
        handler: Option<WebviewLifecycleWakeHandler>,
    ) -> Result<(), DesktopError> {
        let set: SetLifecycleWakeFn =
            self.desktop_symbol("electrobunSetWebviewLifecycleWakeHandler")?;
        if handler.is_some() {
            self.lifecycle_reader()?;
        }
        let mut unregister = self
            .lifecycle_unregister
            .try_lock()
            .map_err(|_| DesktopError::WouldBlock)?;
        desktop_status(unsafe { set(handler) }, 0)?;
        *unregister = handler.map(|_| set);
        Ok(())
    }

    /// Use one reader per view. Drain after creation and on each wake until
    /// WouldBlock, or InvalidHandle after draining the destroyed event.
    pub fn read_webview_lifecycle_event(
        &self,
        webview_id: u32,
    ) -> Result<WebviewLifecycleEvent, DesktopError> {
        read_webview_json(self.lifecycle_reader()?, webview_id, 32768, |bytes| {
            WebviewLifecycleEvent::decode(webview_id, bytes)
        })
    }

    /// Recover after a sequence gap or drain without consuming events. Apply
    /// only events newer than `sequence` when updating this snapshot. Returns
    /// Unavailable on older cores or without a lifecycle wake handler, WouldBlock
    /// before the first observation, and InvalidHandle after removal.
    pub fn get_webview_lifecycle_state(
        &self,
        webview_id: u32,
    ) -> Result<WebviewLifecycleState, DesktopError> {
        if webview_id == 0 {
            return Err(DesktopError::InvalidArgument);
        }
        let get = self.desktop_symbol("electrobunGetWebviewLifecycleState")?;
        read_webview_json(get, webview_id, 32768, |bytes| {
            WebviewLifecycleState::decode(webview_id, bytes)
        })
    }

    pub fn create_webview(&self, options: WebviewOptions<'_>) -> Result<u32, String> {
        let renderer = to_c_string(options.renderer.as_str(), "renderer")?;
        let url = to_c_string(options.url, "webview url")?;
        let partition = to_c_string(options.partition, "partition")?;
        let secret_key = to_c_string(options.secret_key, "secret key")?;
        let preload = to_c_string(options.preload, "preload")?;
        let views_root = to_c_string(options.views_root, "views root")?;

        unsafe {
            (self.symbols.set_next_webview_allowed_protocols)(
                options.allowed_protocols.views,
                options.allowed_protocols.app_data,
            );
        }

        let webview_id = unsafe {
            (self.symbols.create_webview)(
                options.window_id,
                options.host_webview_id,
                renderer.as_ptr(),
                url.as_ptr(),
                options.frame.x,
                options.frame.y,
                options.frame.width,
                options.frame.height,
                options.auto_resize,
                partition.as_ptr(),
                options.callbacks.decide_navigation,
                options.callbacks.event,
                options.callbacks.event_bridge,
                options
                    .callbacks
                    .host_bridge
                    .or(options.callbacks.bun_bridge),
                options.callbacks.internal_bridge,
                secret_key.as_ptr(),
                preload.as_ptr(),
                views_root.as_ptr(),
                options.sandbox,
                options.start_transparent,
                options.start_passthrough,
                options.spell_check,
            )
        };

        if webview_id == 0 {
            return Err(self.last_error());
        }
        Ok(webview_id)
    }

    pub fn resize_webview(
        &self,
        webview_id: u32,
        frame: Rect,
        masks_json: &str,
    ) -> Result<(), String> {
        let masks_json = to_c_string(masks_json, "resize masks json")?;
        unsafe {
            (self.symbols.resize_webview)(
                webview_id,
                frame.x,
                frame.y,
                frame.width,
                frame.height,
                masks_json.as_ptr(),
            );
        }
        self.ensure_last_call_succeeded()
    }

    pub fn load_url_in_webview(&self, webview_id: u32, url: &str) -> Result<(), String> {
        let url = to_c_string(url, "webview url")?;
        unsafe {
            (self.symbols.load_url_in_webview)(webview_id, url.as_ptr());
        }
        self.ensure_last_call_succeeded()
    }

    pub fn load_html_in_webview(&self, webview_id: u32, html: &str) -> Result<(), String> {
        let html = to_c_string(html, "webview html")?;
        unsafe {
            (self.symbols.load_html_in_webview)(webview_id, html.as_ptr());
        }
        self.ensure_last_call_succeeded()
    }

    pub fn can_webview_go_back(&self, webview_id: u32) -> bool {
        unsafe { (self.symbols.webview_can_go_back)(webview_id) }
    }

    pub fn can_webview_go_forward(&self, webview_id: u32) -> bool {
        unsafe { (self.symbols.webview_can_go_forward)(webview_id) }
    }

    pub fn webview_go_back(&self, webview_id: u32) -> Result<(), String> {
        unsafe {
            (self.symbols.webview_go_back)(webview_id);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn webview_go_forward(&self, webview_id: u32) -> Result<(), String> {
        unsafe {
            (self.symbols.webview_go_forward)(webview_id);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn reload_webview(&self, webview_id: u32) -> Result<(), String> {
        unsafe {
            (self.symbols.webview_reload)(webview_id);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn focus_webview(&self, webview_id: u32) -> Result<(), String> {
        let focus: unsafe extern "C" fn(u32) = self._lib.symbol("webviewFocus")?;
        unsafe { focus(webview_id) };
        self.ensure_last_call_succeeded()
    }

    pub fn remove_webview(&self, webview_id: u32) -> Result<(), String> {
        unsafe {
            (self.symbols.webview_remove)(webview_id);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn set_webview_html_content(&self, webview_id: u32, html: &str) -> Result<(), String> {
        let html = to_c_string(html, "webview html")?;
        unsafe {
            (self.symbols.set_webview_html_content)(webview_id, html.as_ptr());
        }
        self.ensure_last_call_succeeded()
    }

    pub fn set_webview_transparent(
        &self,
        webview_id: u32,
        transparent: bool,
    ) -> Result<(), String> {
        unsafe {
            (self.symbols.webview_set_transparent)(webview_id, transparent);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn set_webview_passthrough(
        &self,
        webview_id: u32,
        passthrough: bool,
    ) -> Result<(), String> {
        unsafe {
            (self.symbols.webview_set_passthrough)(webview_id, passthrough);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn set_webview_hidden(&self, webview_id: u32, hidden: bool) -> Result<(), String> {
        unsafe {
            (self.symbols.webview_set_hidden)(webview_id, hidden);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn set_webview_spell_check(&self, webview_id: u32, enabled: bool) -> Result<bool, String> {
        let supported = unsafe { (self.symbols.webview_set_spell_check)(webview_id, enabled) };
        self.ensure_last_call_succeeded()?;
        Ok(supported)
    }

    pub fn set_webview_navigation_rules(
        &self,
        webview_id: u32,
        rules_json: &str,
    ) -> Result<(), String> {
        let rules_json = to_c_string(rules_json, "navigation rules json")?;
        unsafe {
            (self.symbols.set_webview_navigation_rules)(webview_id, rules_json.as_ptr());
        }
        self.ensure_last_call_succeeded()
    }

    pub fn webview_find_in_page(
        &self,
        webview_id: u32,
        search_text: &str,
        forward: bool,
        match_case: bool,
    ) -> Result<(), String> {
        let search_text = to_c_string(search_text, "find text")?;
        unsafe {
            (self.symbols.webview_find_in_page)(
                webview_id,
                search_text.as_ptr(),
                forward,
                match_case,
            );
        }
        self.ensure_last_call_succeeded()
    }

    pub fn webview_stop_find(&self, webview_id: u32) -> Result<(), String> {
        unsafe {
            (self.symbols.webview_stop_find)(webview_id);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn open_webview_devtools(&self, webview_id: u32) -> Result<(), String> {
        unsafe {
            (self.symbols.webview_open_devtools)(webview_id);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn close_webview_devtools(&self, webview_id: u32) -> Result<(), String> {
        unsafe {
            (self.symbols.webview_close_devtools)(webview_id);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn toggle_webview_devtools(&self, webview_id: u32) -> Result<(), String> {
        unsafe {
            (self.symbols.webview_toggle_devtools)(webview_id);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn set_webview_page_zoom(&self, webview_id: u32, zoom_level: f64) -> Result<(), String> {
        unsafe {
            (self.symbols.webview_set_page_zoom)(webview_id, zoom_level);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn get_webview_page_zoom(&self, webview_id: u32) -> f64 {
        unsafe { (self.symbols.webview_get_page_zoom)(webview_id) }
    }

    pub fn send_internal_message_to_webview_json(
        &self,
        webview_id: u32,
        message_json: &str,
    ) -> Result<(), String> {
        let message_json = to_c_string(message_json, "internal message json")?;
        let sent = unsafe {
            (self.symbols.send_internal_message_to_webview)(webview_id, message_json.as_ptr())
        };
        if sent {
            Ok(())
        } else {
            Err(self.last_error())
        }
    }

    pub fn create_wgpu_view(&self, options: WGPUViewOptions) -> Result<u32, String> {
        let wgpu_view_id = unsafe {
            (self.symbols.create_wgpu_view)(
                options.window_id,
                options.frame.x,
                options.frame.y,
                options.frame.width,
                options.frame.height,
                options.auto_resize,
                options.start_transparent,
                options.start_passthrough,
            )
        };

        if wgpu_view_id == 0 {
            return Err(self.last_error());
        }
        Ok(wgpu_view_id)
    }

    pub fn set_wgpu_view_frame(&self, wgpu_view_id: u32, frame: Rect) -> Result<(), String> {
        unsafe {
            (self.symbols.set_wgpu_view_frame)(
                wgpu_view_id,
                frame.x,
                frame.y,
                frame.width,
                frame.height,
            );
        }
        self.ensure_last_call_succeeded()
    }

    pub fn resize_wgpu_view(
        &self,
        wgpu_view_id: u32,
        frame: Rect,
        masks_json: &str,
    ) -> Result<(), String> {
        let masks_json = to_c_string(masks_json, "WGPU resize masks json")?;
        unsafe {
            (self.symbols.resize_wgpu_view)(
                wgpu_view_id,
                frame.x,
                frame.y,
                frame.width,
                frame.height,
                masks_json.as_ptr(),
            );
        }
        self.ensure_last_call_succeeded()
    }

    pub fn set_wgpu_view_transparent(
        &self,
        wgpu_view_id: u32,
        transparent: bool,
    ) -> Result<(), String> {
        unsafe {
            (self.symbols.set_wgpu_view_transparent)(wgpu_view_id, transparent);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn set_wgpu_view_passthrough(
        &self,
        wgpu_view_id: u32,
        passthrough: bool,
    ) -> Result<(), String> {
        unsafe {
            (self.symbols.set_wgpu_view_passthrough)(wgpu_view_id, passthrough);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn set_wgpu_view_hidden(&self, wgpu_view_id: u32, hidden: bool) -> Result<(), String> {
        unsafe {
            (self.symbols.set_wgpu_view_hidden)(wgpu_view_id, hidden);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn remove_wgpu_view(&self, wgpu_view_id: u32) -> Result<(), String> {
        unsafe {
            (self.symbols.remove_wgpu_view)(wgpu_view_id);
        }
        self.ensure_last_call_succeeded()?;
        self.drop_targets
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&wgpu_view_id);
        Ok(())
    }

    pub fn get_wgpu_view_pointer(&self, wgpu_view_id: u32) -> Result<*mut c_void, String> {
        let ptr = unsafe { (self.symbols.get_wgpu_view_pointer)(wgpu_view_id) };
        self.ensure_last_call_succeeded()?;
        Ok(ptr)
    }

    pub fn get_wgpu_view_native_handle(&self, wgpu_view_id: u32) -> Result<*mut c_void, String> {
        let ptr = unsafe { (self.symbols.get_wgpu_view_native_handle)(wgpu_view_id) };
        self.ensure_last_call_succeeded()?;
        Ok(ptr)
    }

    pub fn run_wgpu_view_test(&self, wgpu_view_id: u32) -> Result<(), String> {
        unsafe {
            (self.symbols.run_wgpu_view_test)(wgpu_view_id);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn toggle_wgpu_view_test_shader(&self, wgpu_view_id: u32) -> Result<(), String> {
        unsafe {
            (self.symbols.toggle_wgpu_view_test_shader)(wgpu_view_id);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn close_window(&self, window_id: u32) -> Result<(), String> {
        unsafe {
            (self.symbols.close_window)(window_id);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn request_window_close(&self, window_id: u32) -> Result<(), String> {
        unsafe {
            (self.symbols.request_window_close)(window_id);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn evaluate_javascript_with_no_completion(
        &self,
        webview_id: u32,
        js: &str,
    ) -> Result<(), String> {
        let js = to_c_string(js, "javascript")?;
        unsafe {
            (self.symbols.evaluate_javascript_with_no_completion)(webview_id, js.as_ptr());
        }
        self.ensure_last_call_succeeded()
    }

    pub fn send_host_message_to_webview_json(
        &self,
        webview_id: u32,
        message_json: &str,
    ) -> Result<(), String> {
        let message_json_c = to_c_string(message_json, "host message json")?;
        let sent = unsafe {
            (self.symbols.send_host_message_to_webview_via_transport)(
                webview_id,
                message_json_c.as_ptr(),
            )
        };
        if sent {
            return Ok(());
        }

        let js = format!("window.__electrobun.receiveMessageFromHost({message_json});");
        self.evaluate_javascript_with_no_completion(webview_id, &js)
    }

    pub fn pop_next_queued_host_message_string(&self) -> Option<(u32, String)> {
        let mut webview_id = 0_u32;
        let message_ptr =
            unsafe { (self.symbols.pop_next_queued_host_message)(&mut webview_id as *mut u32) };
        if message_ptr.is_null() {
            return None;
        }

        let message = unsafe { CStr::from_ptr(message_ptr).to_string_lossy().into_owned() };
        unsafe {
            (self.symbols.free_core_string)(message_ptr);
        }
        Some((webview_id, message))
    }

    /// Create a display-only tray. Use [Self::create_tray_with_handler] for menus.
    pub fn create_tray(&self, options: TrayOptions<'_>) -> Result<u32, String> {
        self.create_tray_inner(options, None)
    }

    /// Register a tray click and menu handler at creation time, as required by
    /// Windows. It receives the tray ID and a borrowed action string valid only
    /// during the call. It may run on a native thread and must not unwind.
    /// Hiding retains the handler. Call [Self::remove_tray] before shutdown.
    pub fn create_tray_with_handler(
        &self,
        options: TrayOptions<'_>,
        handler: StatusItemHandler,
    ) -> Result<u32, String> {
        self.create_tray_inner(options, Some(handler))
    }

    fn create_tray_inner(
        &self,
        options: TrayOptions<'_>,
        handler: Option<StatusItemHandler>,
    ) -> Result<u32, String> {
        let title = to_c_string(options.title, "tray title")?;
        let image = to_c_string(options.image, "tray image")?;
        let tray_id = unsafe {
            (self.symbols.create_tray)(
                title.as_ptr(),
                image.as_ptr(),
                options.is_template,
                options.width,
                options.height,
                handler.map(|_| tray_callback as StatusItemHandler),
            )
        };
        if tray_id == 0 {
            return Err(self.last_error());
        }
        TRAY_HANDLERS.lock().unwrap().push(TrayRegistration {
            owner: self.tray_owner,
            id: tray_id,
            handler,
            click: None,
            updating_click: false,
        });
        Ok(tray_id)
    }

    pub fn show_tray(&self, tray_id: u32) -> Result<(), String> {
        let ok = unsafe { (self.symbols.show_tray)(tray_id) };
        if ok {
            Ok(())
        } else {
            Err(self.last_error())
        }
    }

    pub fn hide_tray(&self, tray_id: u32) -> Result<(), String> {
        unsafe {
            (self.symbols.hide_tray)(tray_id);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn set_tray_title(&self, tray_id: u32, title: &str) -> Result<(), String> {
        let title = to_c_string(title, "tray title")?;
        unsafe {
            (self.symbols.set_tray_title)(tray_id, title.as_ptr());
        }
        self.ensure_last_call_succeeded()
    }

    pub fn set_tray_image(&self, tray_id: u32, image: &str) -> Result<(), String> {
        let set: unsafe extern "C" fn(u32, *const c_char) = self._lib.symbol("setTrayImage")?;
        let image = to_c_string(image, "tray image")?;
        unsafe { set(tray_id, image.as_ptr()) };
        self.ensure_last_call_succeeded()
    }

    /// Replace a menu on a tray created with [Self::create_tray_with_handler].
    /// Windows ignores menus without a handler, so report this error directly.
    pub fn set_tray_menu_json(&self, tray_id: u32, menu_json: &str) -> Result<(), String> {
        if !TRAY_HANDLERS.lock().unwrap().iter().any(|tray| {
            tray.owner == self.tray_owner && tray.id == tray_id && tray.handler.is_some()
        }) {
            return Err("tray menus require create_tray_with_handler".into());
        }
        let set: unsafe extern "C" fn(u32, *const c_char) = self._lib.symbol("setTrayMenu")?;
        let menu = to_c_string(menu_json, "tray menu json")?;
        unsafe { set(tray_id, menu.as_ptr()) };
        self.ensure_last_call_succeeded()
    }

    /// Stop accepting new clicks before releasing the native tray. An already
    /// executing callback may finish after removal.
    pub fn remove_tray(&self, tray_id: u32) -> Result<(), String> {
        TRAY_HANDLERS
            .lock()
            .unwrap()
            .retain(|tray| tray.owner != self.tray_owner || tray.id != tray_id);
        unsafe {
            (self.symbols.remove_tray)(tray_id);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn get_tray_bounds(&self, tray_id: u32) -> Result<Rect, String> {
        let ptr = unsafe { (self.symbols.get_tray_bounds)(tray_id) };
        if ptr.is_null() {
            return Err(self.last_error());
        }
        let json = unsafe { CStr::from_ptr(ptr).to_string_lossy().into_owned() };
        Ok(parse_rect_json(&json))
    }

    pub fn set_dock_icon_visible(&self, visible: bool) -> Result<(), String> {
        unsafe {
            (self.symbols.set_dock_icon_visible)(visible);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn is_dock_icon_visible(&self) -> bool {
        unsafe { (self.symbols.is_dock_icon_visible)() }
    }

    fn desktop_symbol<T: Copy>(&self, name: &str) -> Result<T, DesktopError> {
        self._lib
            .symbol(name)
            .map_err(|_| DesktopError::Unavailable)
    }

    /// Snapshot without subscribing. Older cores and platforms without a
    /// system source return [DesktopError::Unavailable].
    pub fn get_system_appearance(&self) -> Result<SystemAppearance, DesktopError> {
        let get: unsafe extern "C" fn(*mut u32, *mut u32, *mut u32) -> u32 =
            self.desktop_symbol("electrobunGetSystemAppearance")?;
        let (mut available, mut flags, mut accent) = (0, 0, 0);
        desktop_status(unsafe { get(&mut available, &mut flags, &mut accent) }, 0)?;
        Ok(SystemAppearance::from_raw(available, flags, accent))
    }

    /// Register on the owner thread, then call [Core::get_system_appearance]
    /// for the initial state. Only subsequent changes trigger a callback.
    /// Pass None to detach before stopping the event loop. Failed changes
    /// preserve the previous subscription.
    pub fn set_system_appearance_change_handler(
        &self,
        handler: Option<SystemAppearanceChangeHandler>,
    ) -> Result<(), DesktopError> {
        let set: SetAppearanceFn =
            self.desktop_symbol("electrobunSetSystemAppearanceChangeHandler")?;
        let mut unregister = self
            .appearance_unregister
            .try_lock()
            .map_err(|_| DesktopError::WouldBlock)?;
        desktop_status(unsafe { set(handler) }, 0)?;
        *unregister = handler.map(|_| set);
        Ok(())
    }

    // The allocating wrapper must release its own JSON. Only use legacy
    // pointers when the copy ABI or its wrapper-side release is unavailable.
    fn display_json(&self, primary: bool) -> Result<String, String> {
        let copy: Result<CopySnapshotFn, _> = self.desktop_symbol("electrobunCopyDisplayJSON");
        if let Ok(copy) = copy {
            match read_display_snapshot(copy, primary) {
                Ok(text) => return Ok(text),
                Err(DesktopError::Unavailable) => {}
                Err(error) => return Err(error.to_string()),
            }
        }
        let get = if primary {
            self.symbols.get_primary_display
        } else {
            self.symbols.get_all_displays
        };
        let ptr = unsafe { get() };
        if ptr.is_null() {
            return Err(self.last_error());
        }
        Ok(unsafe { CStr::from_ptr(ptr).to_string_lossy().into_owned() })
    }

    pub fn get_primary_display(&self) -> Result<Display, String> {
        Ok(parse_display_json(&self.display_json(true)?))
    }

    pub fn get_all_displays(&self) -> Result<Vec<Display>, String> {
        Ok(parse_display_array_json(&self.display_json(false)?))
    }

    /// Subscribe once the UI loop is running, then read the initial snapshot.
    /// A wake may cover multiple changes. Pass None to detach before stopping
    /// the UI loop. Concurrent or reentrant changes return WouldBlock.
    pub fn set_display_change_handler(
        &self,
        handler: Option<DisplayChangeHandler>,
    ) -> Result<(), DesktopError> {
        let set: SetDisplayChangeFn = self.desktop_symbol("electrobunSetDisplayChangeHandler")?;
        let mut unregister = self
            .display_unregister
            .try_lock()
            .map_err(|_| DesktopError::WouldBlock)?;
        desktop_status(unsafe { set(handler) }, 0)?;
        *unregister = handler.map(|_| set);
        Ok(())
    }

    /// Index into the supplied snapshot with the greatest overlap, or the
    /// nearest display when the global logical rectangle is off screen.
    pub fn best_display(&self, displays: &[Display], logical: Rect) -> Result<usize, DesktopError> {
        let best: unsafe extern "C" fn(*const f64, u32, *const f64, *mut u32) -> u32 =
            self.desktop_symbol("electrobunBestDisplay")?;
        let count = u32::try_from(displays.len()).map_err(|_| DesktopError::InvalidArgument)?;
        let records: Vec<_> = displays.iter().map(display_record).collect();
        let mut index = u32::MAX;
        desktop_status(
            unsafe {
                best(
                    records.as_ptr().cast(),
                    count,
                    rect_values(logical).as_ptr(),
                    &mut index,
                )
            },
            0,
        )?;
        if index >= count {
            return Err(DesktopError::InvalidResponse);
        }
        Ok(index as usize)
    }

    /// Convert a global logical rectangle to display-local backing pixels.
    pub fn logical_to_physical(
        &self,
        display: &Display,
        logical: Rect,
    ) -> Result<Rect, DesktopError> {
        convert_rect(
            self.desktop_symbol("electrobunLogicalToPhysical")?,
            display,
            logical,
        )
    }

    /// Convert display-local backing pixels to global logical coordinates.
    pub fn physical_to_logical(
        &self,
        display: &Display,
        pixels: Rect,
    ) -> Result<Rect, DesktopError> {
        convert_rect(
            self.desktop_symbol("electrobunPhysicalToLogical")?,
            display,
            pixels,
        )
    }

    pub fn get_cursor_screen_point(&self) -> Result<Point, String> {
        let ptr = unsafe { (self.symbols.get_cursor_screen_point)() };
        if ptr.is_null() {
            return Err(self.last_error());
        }
        let json = unsafe { CStr::from_ptr(ptr).to_string_lossy().into_owned() };
        Ok(parse_point_json(&json))
    }

    /// Captures a logical desktop rectangle as tightly packed, row-major RGBA pixels.
    /// Fractional origins are aligned down to the logical pixel grid.
    pub fn capture_screen_region(&self, rectangle: Rect) -> Result<Vec<u8>, String> {
        let layout = screen_capture_layout(rectangle)?;
        let mut pixels = Vec::new();
        pixels.try_reserve_exact(layout.byte_len).map_err(|_| {
            format!(
                "failed to allocate {} bytes for screen capture",
                layout.byte_len
            )
        })?;
        pixels.resize(layout.byte_len, 0);

        let captured = unsafe {
            (self.symbols.capture_screen_region)(
                layout.x,
                layout.y,
                layout.width,
                layout.height,
                pixels.as_mut_ptr(),
                layout.byte_len_u64,
            )
        };
        if !captured {
            return Err("failed to capture screen region".to_string());
        }
        Ok(pixels)
    }

    pub fn move_to_trash(&self, path: &str) -> Result<bool, String> {
        let path = to_c_string(path, "path")?;
        Ok(unsafe { (self.symbols.move_to_trash)(path.as_ptr()) })
    }

    pub fn show_item_in_folder(&self, path: &str) -> Result<(), String> {
        let path = to_c_string(path, "path")?;
        unsafe {
            (self.symbols.show_item_in_folder)(path.as_ptr());
        }
        self.ensure_last_call_succeeded()
    }

    pub fn open_external(&self, url: &str) -> Result<bool, String> {
        let url = to_c_string(url, "url")?;
        Ok(unsafe { (self.symbols.open_external)(url.as_ptr()) })
    }

    pub fn open_path(&self, path: &str) -> Result<bool, String> {
        let path = to_c_string(path, "path")?;
        Ok(unsafe { (self.symbols.open_path)(path.as_ptr()) })
    }

    pub fn show_notification(&self, options: NotificationOptions<'_>) -> Result<(), String> {
        let title = to_c_string(options.title, "notification title")?;
        let body = to_c_string(options.body, "notification body")?;
        let subtitle = to_c_string(options.subtitle, "notification subtitle")?;
        unsafe {
            (self.symbols.show_notification)(
                title.as_ptr(),
                body.as_ptr(),
                subtitle.as_ptr(),
                options.silent,
            );
        }
        self.ensure_last_call_succeeded()
    }

    pub fn notification_capabilities(&self) -> NotificationCapabilities {
        let Ok(probe) = self
            ._lib
            .symbol::<unsafe extern "C" fn() -> i32>("notificationCapabilities")
        else {
            return NotificationCapabilities::default();
        };
        let flags = unsafe { probe() };
        NotificationCapabilities {
            click_events: flags & 1 != 0,
            foreground_presentation: flags & 2 != 0,
        }
    }

    /// Submit up to 64 KiB of UTF-8 JSON with id, title, body, subtitle,
    /// silent, showWhenFocused and optional data. Acceptance does not mean
    /// the OS displayed the notification.
    pub fn show_notification_with_options_json(&self, options_json: &str) -> Result<bool, String> {
        if options_json.len() > 64 * 1024 {
            return Err("notification options exceed 64 KiB".into());
        }
        let show: unsafe extern "C" fn(*const c_char) -> bool =
            self._lib.symbol("showNotificationWithOptions")?;
        let options = to_c_string(options_json, "notification options")?;
        Ok(unsafe { show(options.as_ptr()) })
    }

    /// Replace the process-wide click handler on the app's single Core or pass None
    /// to detach. Unregister before shutting down the event loop. A callback
    /// already in progress can finish after removal. Concurrent or reentrant
    /// changes return an error. Retry after the current change finishes.
    pub fn set_notification_handler(
        &self,
        handler: Option<NotificationHandler>,
    ) -> Result<(), String> {
        // Commit native and Rust state together. A wrapper may synchronously
        // dispatch to the UI thread, so waiting here could deadlock it.
        let mut unregister = self
            .notification_unregister
            .try_lock()
            .map_err(|_| "notification handler registration busy")?;
        let set: SetNotificationHandlerFn = self._lib.symbol("setNotificationHandler")?;
        if !unsafe { set(handler) } {
            return Err("notification callbacks unavailable".into());
        }
        *unregister = handler.map(|_| set);
        Ok(())
    }

    /// None means no supported PNG was present (including an oversized image).
    pub fn clipboard_read_png(&self) -> Result<Option<Vec<u8>>, String> {
        let copy: unsafe extern "C" fn(*mut u8, usize) -> usize =
            self._lib.symbol("clipboardCopyPNG")?;
        let size = unsafe { copy(ptr::null_mut(), 0) };
        if size == 0 {
            return Ok(None);
        }
        if !(PNG_SIGNATURE.len()..=MAX_CLIPBOARD_PNG).contains(&size) {
            return Err("invalid clipboard PNG size".into());
        }
        let mut bytes = vec![0; size];
        let written = unsafe { copy(bytes.as_mut_ptr(), size) };
        // The clipboard may have changed between sizing and copying.
        if written == 0 {
            return Ok(None);
        }
        if written > size || written < PNG_SIGNATURE.len() || !bytes.starts_with(PNG_SIGNATURE) {
            return Err("invalid clipboard PNG response".into());
        }
        bytes.truncate(written);
        Ok(Some(bytes))
    }

    /// Submit PNG data to the native clipboard. The platform has no write acknowledgement.
    pub fn clipboard_write_png(&self, bytes: &[u8]) -> Result<(), String> {
        if bytes.len() > MAX_CLIPBOARD_PNG || !bytes.starts_with(PNG_SIGNATURE) {
            return Err("expected PNG data up to 16 MiB".into());
        }
        let write: unsafe extern "C" fn(*const u8, u64) =
            self._lib.symbol("clipboardWriteImage")?;
        unsafe { write(bytes.as_ptr(), bytes.len() as u64) };
        Ok(())
    }

    pub fn clipboard_read_text(&self) -> Result<Option<String>, String> {
        let ptr = unsafe { (self.symbols.clipboard_read_text)() };
        if ptr.is_null() {
            return Ok(None);
        }
        let text = unsafe { CStr::from_ptr(ptr).to_string_lossy().into_owned() };
        Ok(Some(text))
    }

    pub fn clipboard_write_text(&self, text: &str) -> Result<(), String> {
        let text = to_c_string(text, "clipboard text")?;
        unsafe {
            (self.symbols.clipboard_write_text)(text.as_ptr());
        }
        self.ensure_last_call_succeeded()
    }

    pub fn clipboard_clear(&self) -> Result<(), String> {
        unsafe {
            (self.symbols.clipboard_clear)();
        }
        self.ensure_last_call_succeeded()
    }

    pub fn clipboard_available_formats_csv(&self) -> Result<String, String> {
        let ptr = unsafe { (self.symbols.clipboard_available_formats)() };
        if ptr.is_null() {
            return Ok(String::new());
        }
        let formats = unsafe { CStr::from_ptr(ptr).to_string_lossy().into_owned() };
        Ok(formats)
    }

    pub fn set_application_menu_json(
        &self,
        menu_json: &str,
        handler: Option<StatusItemHandler>,
    ) -> Result<(), String> {
        let menu_json = to_c_string(menu_json, "application menu json")?;
        unsafe {
            (self.symbols.set_application_menu)(menu_json.as_ptr(), handler);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn show_context_menu_json(
        &self,
        menu_json: &str,
        handler: Option<StatusItemHandler>,
    ) -> Result<(), String> {
        let menu_json = to_c_string(menu_json, "context menu json")?;
        unsafe {
            (self.symbols.show_context_menu)(menu_json.as_ptr(), handler);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn open_file_dialog(&self, options: OpenFileDialogOptions<'_>) -> Result<String, String> {
        // The low-level C ABI returns a JSON array of selected paths.
        let starting_folder = to_c_string(options.starting_folder, "starting folder")?;
        let allowed_file_types = to_c_string(options.allowed_file_types, "allowed file types")?;
        let ptr = unsafe {
            (self.symbols.open_file_dialog)(
                starting_folder.as_ptr(),
                allowed_file_types.as_ptr(),
                if options.can_choose_files { 1 } else { 0 },
                if options.can_choose_directory { 1 } else { 0 },
                if options.allows_multiple_selection {
                    1
                } else {
                    0
                },
            )
        };
        if ptr.is_null() {
            return Ok(String::new());
        }
        let value = unsafe { CStr::from_ptr(ptr).to_string_lossy().into_owned() };
        Ok(value)
    }

    pub fn show_message_box(&self, options: MessageBoxOptions<'_>) -> Result<c_int, String> {
        let box_type = to_c_string(options.box_type, "message box type")?;
        let title = to_c_string(options.title, "message box title")?;
        let message = to_c_string(options.message, "message box message")?;
        let detail = to_c_string(options.detail, "message box detail")?;
        let buttons_joined = options.buttons.join(",");
        let buttons = to_c_string(&buttons_joined, "message box buttons")?;
        let response = unsafe {
            (self.symbols.show_message_box)(
                box_type.as_ptr(),
                title.as_ptr(),
                message.as_ptr(),
                detail.as_ptr(),
                buttons.as_ptr(),
                options.default_id,
                options.cancel_id,
            )
        };
        self.ensure_last_call_succeeded()?;
        Ok(response)
    }

    pub fn set_global_shortcut_callback(
        &self,
        callback: Option<GlobalShortcutHandler>,
    ) -> Result<(), String> {
        unsafe {
            (self.symbols.set_global_shortcut_callback)(callback);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn register_global_shortcut(&self, accelerator: &str) -> Result<bool, String> {
        let accelerator = to_c_string(accelerator, "accelerator")?;
        Ok(unsafe { (self.symbols.register_global_shortcut)(accelerator.as_ptr()) })
    }

    pub fn unregister_global_shortcut(&self, accelerator: &str) -> Result<bool, String> {
        let accelerator = to_c_string(accelerator, "accelerator")?;
        Ok(unsafe { (self.symbols.unregister_global_shortcut)(accelerator.as_ptr()) })
    }

    pub fn unregister_all_global_shortcuts(&self) -> Result<(), String> {
        unsafe {
            (self.symbols.unregister_all_global_shortcuts)();
        }
        self.ensure_last_call_succeeded()
    }

    pub fn is_global_shortcut_registered(&self, accelerator: &str) -> Result<bool, String> {
        let accelerator = to_c_string(accelerator, "accelerator")?;
        Ok(unsafe { (self.symbols.is_global_shortcut_registered)(accelerator.as_ptr()) })
    }

    pub fn session_get_cookies(
        &self,
        partition: &str,
        filter_json: &str,
    ) -> Result<String, String> {
        let partition = to_c_string(partition, "session partition")?;
        let filter_json = to_c_string(filter_json, "cookie filter json")?;
        let ptr =
            unsafe { (self.symbols.session_get_cookies)(partition.as_ptr(), filter_json.as_ptr()) };
        if ptr.is_null() {
            return Ok("[]".to_string());
        }
        let json = unsafe { CStr::from_ptr(ptr).to_string_lossy().into_owned() };
        Ok(json)
    }

    pub fn session_set_cookie(&self, partition: &str, cookie_json: &str) -> Result<bool, String> {
        let partition = to_c_string(partition, "session partition")?;
        let cookie_json = to_c_string(cookie_json, "cookie json")?;
        Ok(unsafe { (self.symbols.session_set_cookie)(partition.as_ptr(), cookie_json.as_ptr()) })
    }

    pub fn session_remove_cookie(
        &self,
        partition: &str,
        url: &str,
        name: &str,
    ) -> Result<bool, String> {
        let partition = to_c_string(partition, "session partition")?;
        let url = to_c_string(url, "cookie url")?;
        let name = to_c_string(name, "cookie name")?;
        Ok(unsafe {
            (self.symbols.session_remove_cookie)(partition.as_ptr(), url.as_ptr(), name.as_ptr())
        })
    }

    pub fn session_clear_cookies(&self, partition: &str) -> Result<(), String> {
        let partition = to_c_string(partition, "session partition")?;
        unsafe {
            (self.symbols.session_clear_cookies)(partition.as_ptr());
        }
        self.ensure_last_call_succeeded()
    }

    pub fn session_clear_storage_data(
        &self,
        partition: &str,
        storage_types_json: &str,
    ) -> Result<(), String> {
        let partition = to_c_string(partition, "session partition")?;
        let storage_types_json = to_c_string(storage_types_json, "storage types json")?;
        unsafe {
            (self.symbols.session_clear_storage_data)(
                partition.as_ptr(),
                storage_types_json.as_ptr(),
            );
        }
        self.ensure_last_call_succeeded()
    }

    /// Opt in to a single process for this app, channel and optional profile.
    /// Supply only the application arguments, preserving any `--` and omitting
    /// executable/script paths. A missing cwd uses the original launcher cwd.
    /// Call at startup outside callbacks. Core teardown releases the primary.
    pub fn claim_instance(
        &self,
        app: &AppInfo,
        profile: Option<&str>,
        argv: &[&str],
        cwd: Option<&str>,
    ) -> Result<InstanceRole, LaunchError> {
        let request = instance_request(app, profile, argv, cwd)?;
        let claim: unsafe extern "C" fn(*const u8, u32, *mut u32) -> u32 = self
            ._lib
            .symbol("electrobunClaimInstance")
            .map_err(|_| LaunchError::Unavailable)?;
        // Verify teardown support before acquiring ownership.
        let release: ReleaseInstanceFn = self
            ._lib
            .symbol("electrobunReleaseInstance")
            .map_err(|_| LaunchError::Unavailable)?;
        let mut state = self
            .launch
            .try_lock()
            .map_err(|_| LaunchError::WouldBlock)?;
        let mut primary = u32::MAX;
        let status = unsafe { claim(request.as_ptr(), request.len() as u32, &mut primary) };
        desktop_status(status, 0)?;
        match primary {
            0 => Ok(InstanceRole::Forwarded),
            1 => {
                state.release = Some(release);
                Ok(InstanceRole::Primary)
            }
            _ => Err(LaunchError::InvalidResponse),
        }
    }

    /// Register the trusted application's one wake handler before draining
    /// pending opens. While attached, it takes priority over the legacy URL
    /// callback. Pass None to detach. Concurrent changes return WouldBlock.
    pub fn set_launch_wake_handler(
        &self,
        handler: Option<LaunchWakeHandler>,
    ) -> Result<(), LaunchError> {
        let set: SetLaunchWakeFn = self
            ._lib
            .symbol("electrobunSetLaunchWakeHandler")
            .map_err(|_| LaunchError::Unavailable)?;
        // Registration can synchronously wake a consumer. Never wait on it.
        let mut state = self
            .launch
            .try_lock()
            .map_err(|_| LaunchError::WouldBlock)?;
        desktop_status(unsafe { set(handler) }, 0)?;
        state.unregister = handler.map(|_| set);
        Ok(())
    }

    /// A single reader must drain each wake until [LaunchError::WouldBlock].
    /// Success copies one UTF-8 JSON event (url, file or second-instance)
    /// into the returned prefix without a terminator. Keep launch data private.
    /// An empty or short slice returns [LaunchError::BufferTooSmall] with
    /// the required byte count and leaves the event queued.
    pub fn read_launch_event(&self, bytes: &mut [u8]) -> Result<usize, LaunchError> {
        let read: unsafe extern "C" fn(*mut u8, u32, *mut u32) -> u32 = self
            ._lib
            .symbol("electrobunReadLaunchEvent")
            .map_err(|_| LaunchError::Unavailable)?;
        let data = if bytes.is_empty() {
            ptr::null_mut()
        } else {
            bytes.as_mut_ptr()
        };
        let capacity = bytes.len().min(1 << 20) as u32;
        let mut len = 0;
        let status = unsafe { read(data, capacity, &mut len) };
        match desktop_status(status, len) {
            Ok(()) if len > 0 && len <= capacity => Ok(len as usize),
            Ok(()) => Err(LaunchError::InvalidResponse),
            Err(LaunchError::BufferTooSmall(_)) if len <= capacity || len > 1 << 20 => {
                Err(LaunchError::InvalidResponse)
            }
            Err(error) => Err(error),
        }
    }

    pub fn set_url_open_handler(&self, handler: Option<URLOpenHandler>) -> Result<(), String> {
        unsafe {
            (self.symbols.set_url_open_handler)(handler);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn set_app_reopen_handler(&self, handler: Option<AppReopenHandler>) -> Result<(), String> {
        unsafe {
            (self.symbols.set_app_reopen_handler)(handler);
        }
        self.ensure_last_call_succeeded()
    }

    /// Read the current OS login-item state without prompting.
    pub fn get_login_item(&self) -> Result<LoginItemState, DesktopError> {
        let get: unsafe extern "C" fn(*mut u32) -> u32 =
            self.desktop_symbol("electrobunGetLoginItem")?;
        let mut state = u32::MAX;
        desktop_status(unsafe { get(&mut state) }, 0)?;
        LoginItemState::decode(state)
    }

    /// Request a login-item change in response to an explicit user choice.
    pub fn set_login_item(&self, enabled: bool) -> Result<LoginItemState, LoginItemError> {
        let set: unsafe extern "C" fn(bool, *mut u32) -> u32 =
            self.desktop_symbol("electrobunSetLoginItem")?;
        let mut state = u32::MAX;
        if let Err(status) = desktop_status(unsafe { set(enabled, &mut state) }, 0) {
            return Err(LoginItemError {
                status,
                state: (status == DesktopError::Denied && state == 2)
                    .then_some(LoginItemState::RequiresApproval),
            });
        }
        Ok(LoginItemState::decode(state)?)
    }

    /// Relaunch with application arguments only, preserving empty strings and `--`.
    /// Rust's quit-requested notification cannot return a decision, so supply
    /// the same application approval policy here. It must not quit the app.
    /// A veto returns Cancelled without calling Core. On success Core handles
    /// shutdown itself. A failed launch leaves this process running.
    pub fn relaunch(
        &self,
        argv: &[&str],
        before_quit: impl FnOnce() -> bool,
    ) -> Result<(), DesktopError> {
        const LIMIT: usize = 64 * 1024;
        if argv.len() > 4096 {
            return Err(DesktopError::InvalidArgument);
        }
        let mut json = String::from("[");
        for (index, arg) in argv.iter().enumerate() {
            if index != 0 {
                json.push(',');
            }
            if json.len() + arg.len() + 3 > LIMIT || arg.contains('\0') {
                return Err(DesktopError::InvalidArgument);
            }
            json.push_str(&json_string_literal(arg));
            if json.len() >= LIMIT {
                return Err(DesktopError::InvalidArgument);
            }
        }
        json.push(']');
        let launch: unsafe extern "C" fn(*const u8, u32) -> u32 =
            self.desktop_symbol("electrobunRelaunchApproved")?;
        if !before_quit() {
            return Err(DesktopError::Cancelled);
        }
        desktop_status(unsafe { launch(json.as_ptr(), json.len() as u32) }, 0)
    }

    /// Override the default quit behaviour. Pass `None` to restore the SDK
    /// default (stop the event loop so `run_main_thread` returns).
    pub fn set_quit_requested_handler(
        &self,
        handler: Option<QuitRequestedHandler>,
    ) -> Result<(), String> {
        let handler_ptr = match handler {
            Some(handler) => handler as *mut c_void,
            None => ptr::null_mut(),
        };
        QUIT_REQUESTED_USER_HANDLER.store(handler_ptr, Ordering::Release);
        unsafe {
            (self.symbols.set_quit_requested_handler)(Some(quit_requested_trampoline));
        }
        self.ensure_last_call_succeeded()
    }

    /// When enabled (the default), closing the last window quits the app.
    pub fn set_exit_on_last_window_closed(&self, enabled: bool) -> Result<(), String> {
        unsafe {
            (self.symbols.set_exit_on_last_window_closed)(enabled);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn stop_event_loop(&self) -> Result<(), String> {
        unsafe {
            (self.symbols.stop_event_loop)();
        }
        self.ensure_last_call_succeeded()
    }

    pub fn wait_for_shutdown_complete(&self, timeout_ms: c_int) -> Result<(), String> {
        unsafe {
            (self.symbols.wait_for_shutdown_complete)(timeout_ms);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn force_exit(&self, code: c_int) -> ! {
        unsafe {
            (self.symbols.force_exit)(code);
        }
        std::process::exit(code);
    }

    pub fn wgpu_create_surface_for_view(
        &self,
        instance: *mut c_void,
        view: *mut c_void,
    ) -> Result<*mut c_void, String> {
        let surface = unsafe { (self.symbols.wgpu_create_surface_for_view)(instance, view) };
        if surface.is_null() {
            Err(self.last_error())
        } else {
            Ok(surface)
        }
    }

    pub fn wgpu_create_adapter_device_main_thread(
        &self,
        instance: *mut c_void,
        surface: *mut c_void,
    ) -> Result<WgpuAdapterDevice, String> {
        let (pair, status) = self.wgpu_adapter_device(instance, surface);
        if let Err(err) = status {
            // This entry point borrows instance and surface. Only the returned
            // handles are ours. Context construction already holds Dawn.
            if !pair.adapter.is_null() || !pair.device.is_null() {
                let native = WgpuNative::load()
                    .map_err(|cause| format!("{err} (could not release WGPU handles: {cause})"))?;
                native.release("wgpuDeviceRelease", pair.device);
                native.release("wgpuAdapterRelease", pair.adapter);
            }
            return Err(err);
        }
        Ok(pair)
    }

    // An adapter can be returned even when requesting its device fails.
    fn wgpu_adapter_device(
        &self,
        instance: *mut c_void,
        surface: *mut c_void,
    ) -> (WgpuAdapterDevice, Result<(), String>) {
        let mut adapter_device = [0_usize; 2];
        unsafe {
            (self.symbols.wgpu_create_adapter_device_main_thread)(
                instance,
                surface,
                adapter_device.as_mut_ptr() as *mut c_void,
            );
        }
        let adapter = adapter_device[0] as *mut c_void;
        let device = adapter_device[1] as *mut c_void;
        let status = self.ensure_last_call_succeeded().and_then(|()| {
            if adapter.is_null() || device.is_null() {
                Err("missing WGPU adapter or device".to_string())
            } else {
                Ok(())
            }
        });
        (WgpuAdapterDevice { adapter, device }, status)
    }

    pub fn wgpu_surface_configure_main_thread(
        &self,
        surface: *mut c_void,
        config: *mut c_void,
    ) -> Result<(), String> {
        unsafe {
            (self.symbols.wgpu_surface_configure_main_thread)(surface, config);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn wgpu_surface_get_current_texture_main_thread(
        &self,
        surface: *mut c_void,
        surface_texture: *mut c_void,
    ) -> Result<(), String> {
        unsafe {
            (self.symbols.wgpu_surface_get_current_texture_main_thread)(surface, surface_texture);
        }
        self.ensure_last_call_succeeded()
    }

    pub fn wgpu_surface_present_main_thread(&self, surface: *mut c_void) -> Result<c_int, String> {
        let status = unsafe { (self.symbols.wgpu_surface_present_main_thread)(surface) };
        self.ensure_last_call_succeeded()?;
        Ok(status)
    }

    pub fn run_main_thread(&self, app_info: &AppInfo) -> Result<(), String> {
        let identifier = to_c_string(&app_info.identifier, "app identifier")?;
        let name = to_c_string(&app_info.name, "app name")?;
        let channel = to_c_string(&app_info.channel, "app channel")?;
        let status = unsafe {
            (self.symbols.run_main_thread)(identifier.as_ptr(), name.as_ptr(), channel.as_ptr(), 0)
        };
        if status != 0 {
            return Err(self.last_error());
        }
        Ok(())
    }

    fn ensure_last_call_succeeded(&self) -> Result<(), String> {
        let message = self.last_error();
        if message.is_empty() {
            Ok(())
        } else {
            Err(message)
        }
    }

    fn last_error(&self) -> String {
        let ptr = unsafe { (self.symbols.last_error)() };
        if ptr.is_null() {
            return String::new();
        }
        unsafe { CStr::from_ptr(ptr).to_string_lossy().into_owned() }
    }
}

impl Drop for Core {
    fn drop(&mut self) {
        if let Some(unregister) = self
            .lifecycle_unregister
            .get_mut()
            .unwrap_or_else(|e| e.into_inner())
            .take()
        {
            unsafe { unregister(None) };
        }
        let launch = self.launch.get_mut().unwrap_or_else(|e| e.into_inner());
        if let Some(release) = launch.release.take() {
            unsafe { release() };
        }
        if let Some(unregister) = launch.unregister.take() {
            unsafe { unregister(None) };
        }
        if let Some(client) = self.power_client.get() {
            let _ = client.change(None, true);
        }
        if let Some(Ok(functions)) = self.inhibitors.get_mut() {
            // Outstanding tokens can remain if their guards were forgotten.
            let owned = functions.owned.get_mut().unwrap_or_else(|e| e.into_inner());
            for token in owned.drain(..) {
                unsafe { (functions.release)(token) };
            }
        }
        if let Some(unregister) = self
            .appearance_unregister
            .get_mut()
            .unwrap_or_else(|e| e.into_inner())
            .take()
        {
            unsafe { unregister(None) };
        }
        if let Some(unregister) = self
            .display_unregister
            .get_mut()
            .unwrap_or_else(|e| e.into_inner())
            .take()
        {
            unsafe { unregister(None) };
        }
        for (view, setter) in self
            .drop_targets
            .get_mut()
            .unwrap_or_else(|e| e.into_inner())
            .drain()
        {
            if let Some(set) = setter {
                unsafe { set(view, 0, None) };
            }
        }
        // Unregister all tray callbacks before native removal. Removing a
        // tray can itself run the event loop and dispatch pending clicks.
        let mut trays = Vec::new();
        TRAY_HANDLERS.lock().unwrap().retain(|tray| {
            if tray.owner == self.tray_owner {
                trays.push(tray.id);
                return false;
            }
            true
        });
        for id in trays {
            unsafe { (self.symbols.remove_tray)(id) };
        }
        // Exclusive access on drop. Use the exact setter that registered the
        // handler, while its library is still loaded.
        if let Some(unregister) = self
            .notification_unregister
            .get_mut()
            .unwrap_or_else(|e| e.into_inner())
            .take()
        {
            unsafe { unregister(None) };
        }
        // The core joins its updater worker before the library can unload.
        self.updater.shutdown_if_configured();
        self.insights_shutdown();
    }
}

fn core_library_name() -> &'static str {
    if cfg!(windows) {
        "ElectrobunCore.dll"
    } else if cfg!(target_os = "macos") {
        "libElectrobunCore.dylib"
    } else {
        "libElectrobunCore.so"
    }
}

#[derive(Debug, PartialEq)]
struct ScreenCaptureLayout {
    x: f64,
    y: f64,
    width: u32,
    height: u32,
    byte_len: usize,
    byte_len_u64: u64,
}

fn screen_capture_layout(rectangle: Rect) -> Result<ScreenCaptureLayout, String> {
    if !rectangle.x.is_finite() || !rectangle.y.is_finite() {
        return Err("screen capture origin must be finite".to_string());
    }
    if !rectangle.width.is_finite()
        || !rectangle.height.is_finite()
        || rectangle.width <= 0.0
        || rectangle.height <= 0.0
        || rectangle.width.fract() != 0.0
        || rectangle.height.fract() != 0.0
        || rectangle.width > u32::MAX as f64
        || rectangle.height > u32::MAX as f64
    {
        return Err(
            "screen capture dimensions must be positive integers no greater than u32::MAX"
                .to_string(),
        );
    }

    let width = rectangle.width as u32;
    let height = rectangle.height as u32;
    let byte_len_u64 = u64::from(width)
        .checked_mul(u64::from(height))
        .and_then(|pixels| pixels.checked_mul(4))
        .ok_or_else(|| "screen capture byte length overflowed u64".to_string())?;
    let byte_len = usize::try_from(byte_len_u64)
        .map_err(|_| "screen capture exceeds the addressable memory size".to_string())?;
    if byte_len > isize::MAX as usize {
        return Err("screen capture exceeds the maximum allocation size".to_string());
    }

    Ok(ScreenCaptureLayout {
        x: rectangle.x.floor(),
        y: rectangle.y.floor(),
        width,
        height,
        byte_len,
        byte_len_u64,
    })
}

fn wgpu_library_name() -> &'static str {
    if cfg!(windows) {
        "webgpu_dawn.dll"
    } else if cfg!(target_os = "macos") {
        "libwebgpu_dawn.dylib"
    } else {
        "libwebgpu_dawn.so"
    }
}

fn to_c_string(value: &str, label: &str) -> Result<CString, String> {
    CString::new(value).map_err(|_| format!("{label} contains an interior null byte"))
}

pub extern "C" fn allow_all_navigation(_: u32, _: *const c_char) -> u32 {
    1
}

pub extern "C" fn noop_webview_event(_: u32, _: *const c_char, _: *const c_char) {}

pub extern "C" fn noop_webview_post_message(_: u32, _: *const c_char) {}

pub fn c_string_to_string(value: *const c_char) -> String {
    if value.is_null() {
        return String::new();
    }
    unsafe { CStr::from_ptr(value).to_string_lossy().into_owned() }
}

pub fn json_string_literal(value: &str) -> String {
    let mut out = String::with_capacity(value.len() + 2);
    out.push('"');
    for ch in value.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            ch if ch < ' ' => out.push_str(&format!("\\u{:04x}", ch as u32)),
            ch => out.push(ch),
        }
    }
    out.push('"');
    out
}

pub fn json_string_field(source: &str, key: &str) -> Option<String> {
    let needle = format!("\"{key}\"");
    let key_index = source.find(&needle)?;
    let after_key = &source[key_index + needle.len()..];
    let colon_index = after_key.find(':')?;
    let after_colon = after_key[colon_index + 1..].trim_start();
    let mut chars = after_colon.char_indices();
    let (_, first) = chars.next()?;
    if first != '"' {
        return None;
    }

    let mut value = String::new();
    let mut escaped = false;
    for (_, ch) in chars {
        if escaped {
            match ch {
                '"' => value.push('"'),
                '\\' => value.push('\\'),
                '/' => value.push('/'),
                'b' => value.push('\u{0008}'),
                'f' => value.push('\u{000c}'),
                'n' => value.push('\n'),
                'r' => value.push('\r'),
                't' => value.push('\t'),
                'u' => {
                    return None;
                }
                other => value.push(other),
            }
            escaped = false;
            continue;
        }

        match ch {
            '\\' => escaped = true,
            '"' => return Some(value),
            other => value.push(other),
        }
    }

    None
}

pub fn json_number_field(source: &str, key: &str) -> Option<f64> {
    let needle = format!("\"{key}\"");
    let key_index = source.find(&needle)?;
    let after_key = &source[key_index + needle.len()..];
    let colon_index = after_key.find(':')?;
    let after_colon = after_key[colon_index + 1..].trim_start();
    let number: String = after_colon
        .chars()
        .take_while(|ch| ch.is_ascii_digit() || matches!(ch, '-' | '+' | '.' | 'e' | 'E'))
        .collect();
    number.parse().ok()
}

pub fn json_bool_field(source: &str, key: &str) -> Option<bool> {
    let needle = format!("\"{key}\"");
    let key_index = source.find(&needle)?;
    let after_key = &source[key_index + needle.len()..];
    let colon_index = after_key.find(':')?;
    let after_colon = after_key[colon_index + 1..].trim_start();
    if after_colon.starts_with("true") {
        Some(true)
    } else if after_colon.starts_with("false") {
        Some(false)
    } else {
        None
    }
}

/// Returns the text of a nested JSON object, braces included, so the field
/// helpers above can be scoped to it instead of scanning the whole document.
pub fn json_object_field<'a>(source: &'a str, key: &str) -> Option<&'a str> {
    let needle = format!("\"{key}\"");
    let key_index = source.find(&needle)?;
    let after_key = &source[key_index + needle.len()..];
    let colon_index = after_key.find(':')?;
    let value = after_key[colon_index + 1..].trim_start();
    let value_offset = after_key.len() - value.len();
    if !value.starts_with('{') {
        return None;
    }

    let start = key_index + needle.len() + value_offset;
    let mut depth = 0usize;
    let mut in_string = false;
    let mut escaped = false;
    for (index, ch) in source[start..].char_indices() {
        if escaped {
            escaped = false;
            continue;
        }
        if in_string {
            match ch {
                '\\' => escaped = true,
                '"' => in_string = false,
                _ => {}
            }
            continue;
        }
        match ch {
            '"' => in_string = true,
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if depth == 0 {
                    return Some(&source[start..start + index + 1]);
                }
            }
            _ => {}
        }
    }

    None
}

fn parse_rect_json(json: &str) -> Rect {
    Rect {
        x: json_number_field(json, "x").unwrap_or_default(),
        y: json_number_field(json, "y").unwrap_or_default(),
        width: json_number_field(json, "width").unwrap_or_default(),
        height: json_number_field(json, "height").unwrap_or_default(),
    }
}

fn parse_point_json(json: &str) -> Point {
    Point {
        x: json_number_field(json, "x").unwrap_or_default(),
        y: json_number_field(json, "y").unwrap_or_default(),
    }
}

fn parse_display_json(json: &str) -> Display {
    let bounds = extract_object_field(json, "bounds")
        .map(|value| parse_rect_json(value))
        .unwrap_or_default();
    let work_area = extract_object_field(json, "workArea")
        .map(|value| parse_rect_json(value))
        .unwrap_or_default();
    Display {
        id: json_number_field(json, "id").unwrap_or_default() as i64,
        bounds,
        work_area,
        scale_factor: json_number_field(json, "scaleFactor").unwrap_or(1.0),
        is_primary: json_bool_field(json, "isPrimary").unwrap_or(false),
    }
}

fn parse_display_array_json(json: &str) -> Vec<Display> {
    let mut displays = Vec::new();
    let mut depth = 0_i32;
    let mut object_start: Option<usize> = None;

    for (index, ch) in json.char_indices() {
        match ch {
            '{' => {
                if depth == 0 {
                    object_start = Some(index);
                }
                depth += 1;
            }
            '}' => {
                depth -= 1;
                if depth == 0 {
                    if let Some(start) = object_start.take() {
                        displays.push(parse_display_json(&json[start..=index]));
                    }
                }
            }
            _ => {}
        }
    }

    displays
}

fn extract_object_field<'a>(json: &'a str, key: &str) -> Option<&'a str> {
    let needle = format!("\"{key}\"");
    let key_index = json.find(&needle)?;
    let after_key = &json[key_index + needle.len()..];
    let colon_index = after_key.find(':')?;
    let after_colon_offset = key_index + needle.len() + colon_index + 1;
    let after_colon = json[after_colon_offset..].trim_start();
    let trim_offset = json[after_colon_offset..].len() - after_colon.len();
    let start = after_colon_offset + trim_offset;
    if !json[start..].starts_with('{') {
        return None;
    }

    let mut depth = 0_i32;
    for (relative_index, ch) in json[start..].char_indices() {
        match ch {
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if depth == 0 {
                    return Some(&json[start..=start + relative_index]);
                }
            }
            _ => {}
        }
    }

    None
}

fn home_dir() -> Result<String, String> {
    std::env::var(if cfg!(windows) { "USERPROFILE" } else { "HOME" })
        .or_else(|_| std::env::var("HOME"))
        .map_err(|_| "failed to resolve home directory".to_string())
}

fn temp_dir() -> String {
    std::env::var(if cfg!(windows) { "TEMP" } else { "TMPDIR" })
        .or_else(|_| std::env::var("TMP"))
        .unwrap_or_else(|_| if cfg!(windows) { "C:\\Temp" } else { "/tmp" }.to_string())
}

fn app_data_dir(home: &str) -> String {
    if cfg!(target_os = "macos") {
        join_path(home, "Library/Application Support")
    } else if cfg!(windows) {
        std::env::var("LOCALAPPDATA").unwrap_or_else(|_| join_path(home, "AppData/Local"))
    } else {
        std::env::var("XDG_DATA_HOME").unwrap_or_else(|_| join_path(home, ".local/share"))
    }
}

fn config_dir(home: &str) -> String {
    if cfg!(target_os = "macos") {
        join_path(home, "Library/Application Support")
    } else if cfg!(windows) {
        std::env::var("APPDATA").unwrap_or_else(|_| join_path(home, "AppData/Roaming"))
    } else {
        std::env::var("XDG_CONFIG_HOME").unwrap_or_else(|_| join_path(home, ".config"))
    }
}

fn cache_dir(home: &str) -> String {
    if cfg!(target_os = "macos") {
        join_path(home, "Library/Caches")
    } else if cfg!(windows) {
        std::env::var("LOCALAPPDATA").unwrap_or_else(|_| join_path(home, "AppData/Local"))
    } else {
        std::env::var("XDG_CACHE_HOME").unwrap_or_else(|_| join_path(home, ".cache"))
    }
}

fn logs_dir(home: &str) -> String {
    if cfg!(target_os = "macos") {
        join_path(home, "Library/Logs")
    } else {
        cache_dir(home)
    }
}

fn user_dir(home: &str, name: &str) -> String {
    join_path(home, name)
}

fn join_path(base: &str, child: &str) -> String {
    let mut path = PathBuf::from(base);
    path.push(child);
    path.to_string_lossy().into_owned()
}

fn app_scoped_dir(base: &str, app_info: &AppInfo) -> String {
    if app_info.identifier.is_empty() || app_info.channel.is_empty() {
        return base.to_string();
    }
    let install_root_name = effective_install_root_name(&app_info.channel);
    join_path(&join_path(base, &app_info.identifier), &install_root_name)
}

fn is_safe_install_root_name(value: &str) -> bool {
    if value.is_empty() || value.len() > 256 || value == "." || value == ".." {
        return false;
    }
    if value
        .bytes()
        .any(|byte| byte < 0x20 || byte == 0x7f || byte == b'/' || byte == b'\\')
    {
        return false;
    }
    if cfg!(windows)
        && (value.ends_with(' ')
            || value.ends_with('.')
            || value.bytes().any(|byte| b"\"%*:<>?|".contains(&byte)))
    {
        return false;
    }
    true
}

fn effective_install_root_name(fallback: &str) -> String {
    match std::env::var(INSTALL_ROOT_NAME_ENVIRONMENT_VARIABLE) {
        Ok(candidate) if is_safe_install_root_name(&candidate) => candidate,
        _ => fallback.to_string(),
    }
}

#[cfg(test)]
mod installation_tests {
    use super::*;
    use std::sync::atomic::AtomicUsize;
    use std::sync::Mutex;

    static CONFIGURATION: Mutex<Option<String>> = Mutex::new(None);
    static FREED: AtomicUsize = AtomicUsize::new(0);

    unsafe extern "C" fn configure(config: *const c_char) -> bool {
        *CONFIGURATION.lock().unwrap() = Some(c_string_to_string(config));
        true
    }

    unsafe extern "C" fn installation_id() -> *mut c_char {
        CString::new("0123456789abcdef0123456789abcdef").unwrap().into_raw()
    }

    unsafe extern "C" fn free(value: *mut c_char) {
        drop(CString::from_raw(value));
        FREED.fetch_add(1, Ordering::SeqCst);
    }

    #[test]
    fn hosting_only_and_disabled_insights_resolve_the_same_local_identity() {
        let version = r#"{"managed":{"appId":"app_123"},"channel":"stable"}"#;
        for build in [
            "{}",
            r#"{"insights":null}"#,
            r#"{"insights":{"appId":"app_123","enabled":false}}"#,
            r#"{"insights":{"appId":"app_123","enabled":true}}"#,
        ] {
            let config = installation_config_from_json(build, version, "/profile/insights".into()).unwrap();
            assert_eq!(config.app_id.as_deref(), Some("app_123"));
            assert_eq!(config.storage_path, "/profile/insights");
            let json = config.to_json();
            assert_eq!(insights_json_object_fields(&json).unwrap().len(), 2);
            assert!(insights_json_field(&json, "enabled").is_none());
        }
        assert!(insights_config_from_json("{}", version, "/profile/insights".into()).is_none());
        let config = installation_config_from_json(
            r#"{"insights":{"appId":"app_123","enabled":false}}"#,
            "{}",
            "/profile/insights".into(),
        ).unwrap();
        assert_eq!(config.app_id.as_deref(), Some("app_123"));
        let config = installation_config_from_json(
            r#"{"managed":{"appId":"app_123"}}"#,
            "{}",
            "/profile/insights".into(),
        ).unwrap();
        assert_eq!(config.app_id.as_deref(), Some("app_123"));
    }

    #[test]
    fn applications_without_managed_services_still_have_local_identity() {
        for build in ["{}", r#"{"example":{"managed":{"appId":"other_app"}}}"#] {
            let config = installation_config_from_json(build, "{}", "/profile/insights".into()).unwrap();
            assert!(config.app_id.is_none());
            assert_eq!(config.storage_path, "/profile/insights");
            let json = config.to_json();
            assert!(insights_json_field(&json, "appId").is_none());
            assert_eq!(insights_json_object_fields(&json).unwrap().len(), 1);
        }
    }

    #[test]
    fn identity_rejects_conflicting_or_malformed_service_scopes() {
        for (build, version) in [
            (r#"{"insights":{"appId":"app_one"}}"#, r#"{"managed":{"appId":"app_two"}}"#),
            (r#"{"managed":{"appId":"app_one"}}"#, r#"{"managed":{"appId":"app_two"}}"#),
            (r#"{"insights":{"appId":null}}"#, r#"{"managed":{"appId":"app_one"}}"#),
            ("{}", r#"{"managed":{"appId":""}}"#),
            ("{}", r#"{"managed":"app_one"}"#),
            ("{", r#"{"managed":{"appId":"app_one"}}"#),
        ] {
            assert!(installation_config_from_json(build, version, "profile".into()).is_none(), "{build} / {version}");
        }
    }

    #[test]
    fn shared_getter_calls_only_identity_symbols_and_frees_native_string() {
        let api = InstallationSymbols { configure: Some(configure), installation_id: Some(installation_id) };
        let config = InstallationConfig { app_id: Some("app_123".into()), storage_path: "/profile with spaces/insights".into() };
        assert!(api.configure(&config).unwrap());
        let payload = CONFIGURATION.lock().unwrap().clone().unwrap();
        assert_eq!(insights_json_string(&payload, "appId"), config.app_id);
        assert_eq!(insights_json_string(&payload, "storagePath").unwrap(), config.storage_path);
        assert_eq!(api.get_id(free).as_deref(), Some("0123456789abcdef0123456789abcdef"));
        assert_eq!(FREED.load(Ordering::SeqCst), 1);

        let unavailable = InstallationSymbols::default();
        assert!(!unavailable.configure(&config).unwrap());
        assert!(unavailable.get_id(free).is_none());
        assert_eq!(FREED.load(Ordering::SeqCst), 1);
    }
}

#[cfg(test)]
mod insights_tests {
    use super::{
        insights_app_info_from_json, insights_config_from_json, insights_decode_string,
        insights_json_field, InsightsConfig, DEFAULT_INSIGHTS_API_URL,
    };

    #[test]
    fn managed_service_defaults_without_an_api_url_and_keeps_explicit_overrides() {
        let config = insights_config_from_json(
            r#"{"insights":{"appId":"app_123"}}"#,
            r#"{"channel":"stable"}"#,
            "/profile/insights".into(),
        ).unwrap();
        assert_eq!(config.api_url, DEFAULT_INSIGHTS_API_URL);
        assert!(!config.enabled);
        assert_eq!(InsightsConfig::default().api_url, DEFAULT_INSIGHTS_API_URL);
        assert!(!InsightsConfig::default().enabled);
        assert_eq!(
            insights_decode_string(insights_json_field(&config.to_json(), "apiUrl").unwrap()).unwrap(),
            DEFAULT_INSIGHTS_API_URL,
        );
        let override_config = insights_config_from_json(
            r#"{"insights":{"appId":"app_123","apiUrl":"http://127.0.0.1:8787"}}"#,
            r#"{"channel":"canary"}"#,
            "/profile/insights".into(),
        ).unwrap();
        assert_eq!(override_config.api_url, "http://127.0.0.1:8787");
        for value in ["null", "false", "123", r#""""#] {
            let build = format!(r#"{{"insights":{{"appId":"app_123","apiUrl":{value}}}}}"#);
            assert!(insights_config_from_json(&build, r#"{"channel":"stable"}"#, "profile".into()).is_none());
        }
    }

    #[test]
    fn storage_profile_requires_top_level_app_identifier() {
        for version in [
            "{}",
            r#"{"identifier":""}"#,
            r#"{"identifier":null}"#,
            r#"{"example":{"identifier":"other.app","name":"Other","channel":"stable"}}"#,
        ] {
            assert!(insights_app_info_from_json(version).is_none(), "{version}");
        }
        let info = insights_app_info_from_json(
            r#"{"example":{"identifier":"other.app","name":"Other","channel":"stable"},"identifier":"actual.app"}"#,
        ).unwrap();
        assert_eq!(info.identifier, "actual.app");
        assert_eq!(info.name, "Electrobun");
        assert_eq!(info.channel, "dev");
    }

    #[test]
    fn bundled_managed_custom_origin_preserves_identity_and_disabled_collection() {
        // Hutch has already selected this origin for both managed updates and
        // Insights; the SDK passes it to the core without changing its scope.
        let config = insights_config_from_json(
            r#"{"insights":{"appId":"app_123","apiUrl":"https://updates.example.test"},"managed":{"appId":"app_123","baseUrl":"https://updates.example.test"}}"#,
            r#"{"version":"1.5.0","hash":"custom-build","channel":"stable","managed":{"appId":"app_123","baseUrl":"https://updates.example.test"}}"#,
            "/profile/insights".into(),
        ).unwrap();
        assert_eq!(config.api_url, "https://updates.example.test");
        assert_eq!(config.app_id, "app_123");
        assert_eq!(config.version, "1.5.0");
        assert_eq!(config.build_hash, "custom-build");
        assert_eq!(config.channel, "stable");
        assert!(!config.enabled);
        assert_eq!(
            insights_decode_string(insights_json_field(&config.to_json(), "apiUrl").unwrap()).unwrap(),
            "https://updates.example.test",
        );
    }

    #[test]
    fn bundled_insights_preserve_external_distribution_and_build_identity() {
        let config = insights_config_from_json(
            r#"{"insights":{"appId":"app_123","apiUrl":"https://cloud.example/v1/electrobun","enabled":true},"updateAuthority":"external","distribution":"app-store"}"#,
            r#"{"version":"2.1.0","hash":"abc123","channel":"stable"}"#,
            "/profile/insights".into(),
        ).unwrap();
        assert_eq!(config.app_id, "app_123");
        assert_eq!(config.storage_path, "/profile/insights");
        assert_eq!(config.version, "2.1.0");
        assert_eq!(config.build_hash, "abc123");
        assert_eq!(config.update_authority, "external");
        assert_eq!(config.distribution, "app-store");
        assert!(config.enabled);
    }

    #[test]
    fn immutable_packaged_distribution_takes_precedence_over_build_defaults() {
        let config = insights_config_from_json(
            r#"{"insights":{"appId":"a","apiUrl":"https://cloud.example"},"updateAuthority":"direct","distribution":"direct"}"#,
            r#"{"channel":"stable","updateAuthority":"external","distribution":"app-store"}"#,
            "profile".into(),
        ).unwrap();
        assert_eq!(config.update_authority, "external");
        assert_eq!(config.distribution, "app-store");
    }

    #[test]
    fn every_channel_requires_explicit_opt_in_and_nested_flags_do_not_opt_in() {
        for channel in [None, Some("dev"), Some("canary"), Some("stable")] {
            let version = channel.map_or_else(|| "{}".into(), |value| format!(r#"{{"channel":"{value}"}}"#));
            for extras in [
                "",
                r#", "example":{"enabled":true}"#,
                r#", "enabled":false"#,
            ] {
                let build = format!(
                    r#"{{"insights":{{"appId":"a","apiUrl":"https://cloud.example"{extras}}}}}"#
                );
                assert!(
                    !insights_config_from_json(&build, &version, "profile".into())
                        .unwrap()
                        .enabled
                );
            }
            let build = r#"{"insights":{"appId":"a","apiUrl":"https://cloud.example","enabled":true}}"#;
            assert!(
                insights_config_from_json(build, &version, "profile".into())
                    .unwrap()
                    .enabled
            );
        }
    }

    #[test]
    fn malformed_or_nested_configuration_cannot_enable_collection() {
        for build in [
            "{}",
            r#"{"example":{"insights":{"appId":"a","apiUrl":"https://cloud.example"}}}"#,
            r#"{"insights":{"example":{"appId":"a","apiUrl":"https://cloud.example"}}}"#,
            r#"{"insights":{"appId":"a","apiUrl":"https://cloud.example","enabled":"true"}}"#,
            r#"{"insights":{"appId":"a","apiUrl":"https://cloud.example","enabled":true,"enabled":false}}"#,
            r#"{"insights":{"appId":"a","apiUrl":"https://cloud.example"},}"#,
            r#"{"insights":{"appId":"a","apiUrl":"https://cloud.example"}} garbage"#,
            r#"{"insights":{"appId":"a","apiUrl":"https://cloud.example"},"bad":01}"#,
        ] {
            assert!(
                insights_config_from_json(build, r#"{"channel":"stable"}"#, "profile".into())
                    .is_none(),
                "{build}"
            );
        }
    }

    #[test]
    fn serialization_escapes_paths_and_ids_and_preserves_unicode() {
        let config = InsightsConfig {
            app_id: "app\"\\\n雪".into(),
            storage_path: "C:\\Users\\Name\\insights".into(),
            ..InsightsConfig::default()
        };
        let json = config.to_json();
        assert_eq!(
            insights_decode_string(insights_json_field(&json, "appId").unwrap()).unwrap(),
            config.app_id
        );
        assert_eq!(
            insights_decode_string(insights_json_field(&json, "storagePath").unwrap()).unwrap(),
            config.storage_path
        );
        assert_eq!(
            insights_decode_string(r#""\u96ea\ud83d\ude00""#).unwrap(),
            "雪😀"
        );
        assert!(insights_decode_string(r#""\ud800""#).is_none());
    }
}

#[cfg(test)]
mod install_root_name_tests {
    use super::{is_safe_install_root_name, AppInfo};

    #[test]
    fn validates_launcher_install_root_leaf() {
        assert!(is_safe_install_root_name("stable"));
        assert!(is_safe_install_root_name("Legacy App"));
        for invalid in ["", ".", "..", "nested/root", "nested\\root", "line\nbreak"] {
            assert!(!is_safe_install_root_name(invalid));
        }
    }

    #[test]
    fn packaged_mode_uses_canonical_release_channels() {
        for channel in ["stable", "canary"] {
            assert!(AppInfo {
                identifier: String::new(),
                name: String::new(),
                channel: channel.to_string(),
            }
            .is_packaged());
        }
        for channel in ["", "dev", "production", "nightly"] {
            assert!(!AppInfo {
                identifier: String::new(),
                name: String::new(),
                channel: channel.to_string(),
            }
            .is_packaged());
        }
    }
}

#[cfg(test)]
mod screen_capture_tests {
    use super::{screen_capture_layout, Rect};

    #[test]
    fn validates_and_aligns_capture_rectangle() {
        let layout = screen_capture_layout(Rect::new(-1.25, 3.99, 2.0, 3.0)).unwrap();
        assert_eq!(layout.x, -2.0);
        assert_eq!(layout.y, 3.0);
        assert_eq!(layout.width, 2);
        assert_eq!(layout.height, 3);
        assert_eq!(layout.byte_len, 24);
        assert_eq!(layout.byte_len_u64, 24);
    }

    #[test]
    fn rejects_invalid_capture_rectangles_before_allocation() {
        for rectangle in [
            Rect::new(f64::NAN, 0.0, 1.0, 1.0),
            Rect::new(0.0, f64::INFINITY, 1.0, 1.0),
            Rect::new(0.0, 0.0, 0.0, 1.0),
            Rect::new(0.0, 0.0, 1.0, -1.0),
            Rect::new(0.0, 0.0, 1.5, 1.0),
            Rect::new(0.0, 0.0, u32::MAX as f64 + 1.0, 1.0),
        ] {
            assert!(screen_capture_layout(rectangle).is_err());
        }
    }

    #[test]
    fn rejects_capture_byte_length_overflow() {
        let error = screen_capture_layout(Rect::new(0.0, 0.0, u32::MAX as f64, u32::MAX as f64))
            .unwrap_err();
        assert!(error.contains("overflowed u64"));
    }
}

#[cfg(test)]
mod updater_tests {
    use super::*;

    const LOCAL: &str = r#"{"version":"1.0","hash":"old","baseUrl":"https://example.invalid","channel":"stable","name":"Demo","displayName":"Demo 雪","identifier":"dev.demo","managed":{"appId":"app_1","apiUrl":"https://managed.invalid"},"updateAuthority":"direct"}"#;
    const UPDATE: &str =
        r#"{"version":"2.0","hash":"new","updateAvailable":true,"updateReady":true,"error":""}"#;
    const ACCEPTED: &str =
        r#"{"schemaVersion":1,"accepted":true,"operationId":"operation-1","error":null}"#;

    fn state_json(quit_ready: bool) -> String {
        format!(
            r#"{{"schemaVersion":1,"revision":18446744073709551615,"operationId":"operation-1","operation":"requestApply","operationState":"awaitingApproval","localInfo":{LOCAL},"updateInfo":{UPDATE},"approval":{{"id":"approval-1","preparedHash":"new"}},"quitReady":{quit_ready},"channelRoot":"/profile/update","operations":[{{"operationId":"prior-check","operation":"check","state":"completed","error":null,"updateInfo":{UPDATE}}}]}}"#
        )
    }

    fn events_json() -> &'static str {
        r#"{"schemaVersion":1,"entries":[{"sequence":18446744073709551615,"operationId":"operation-1","status":"download-progress","message":"Downloading 雪","timestamp":-123,"details":{"fromHash":"old","toHash":"new","currentHash":"old","latestHash":"new","patchNumber":2,"totalPatchesApplied":1,"progress":12.5,"bytesDownloaded":18446744073709551615,"totalBytes":18446744073709551615,"usedPatchPath":true,"errorMessage":"","url":"https://example.invalid/update","zstdPath":"/app/bin/zstd","exitCode":null}}],"nextSequence":18446744073709551615,"oldestSequence":4,"overflow":true}"#
    }

    #[derive(Default)]
    struct FakeCore {
        configured: Vec<String>,
        requests: Vec<String>,
        event_cursors: Vec<(u64, u32)>,
        calls: Vec<&'static str>,
        freed: usize,
        configuration_fails: bool,
        response: Option<Vec<u8>>,
        null_response: bool,
    }

    static TEST_LOCK: Mutex<()> = Mutex::new(());
    static FAKE: Mutex<Option<FakeCore>> = Mutex::new(None);

    fn reset_fake() {
        *FAKE.lock().unwrap() = Some(FakeCore::default());
    }

    fn fake_response(default: &str) -> *mut c_char {
        let fake = FAKE.lock().unwrap();
        let fake = fake.as_ref().unwrap();
        if fake.null_response {
            return ptr::null_mut();
        }
        let response = fake.response.as_deref().unwrap_or(default.as_bytes());
        CString::new(response).unwrap().into_raw()
    }

    unsafe extern "C" fn configure(value: *const c_char) -> bool {
        let mut fake = FAKE.lock().unwrap();
        let fake = fake.as_mut().unwrap();
        fake.calls.push("configure");
        fake.configured.push(c_string_to_string(value));
        !fake.configuration_fails
    }

    unsafe extern "C" fn request(value: *const c_char) -> *mut c_char {
        {
            let mut fake = FAKE.lock().unwrap();
            let fake = fake.as_mut().unwrap();
            fake.calls.push("request");
            fake.requests.push(c_string_to_string(value));
        }
        fake_response(ACCEPTED)
    }

    unsafe extern "C" fn get_state() -> *mut c_char {
        FAKE.lock().unwrap().as_mut().unwrap().calls.push("state");
        fake_response(&state_json(false))
    }

    unsafe extern "C" fn get_events(after: u64, limit: u32) -> *mut c_char {
        {
            let mut fake = FAKE.lock().unwrap();
            let fake = fake.as_mut().unwrap();
            fake.calls.push("events");
            fake.event_cursors.push((after, limit));
        }
        fake_response(events_json())
    }

    unsafe extern "C" fn shutdown() {
        FAKE.lock()
            .unwrap()
            .as_mut()
            .unwrap()
            .calls
            .push("shutdown");
    }

    unsafe extern "C" fn free(value: *mut c_char) {
        drop(CString::from_raw(value));
        let mut fake = FAKE.lock().unwrap();
        let fake = fake.as_mut().unwrap();
        fake.calls.push("free");
        fake.freed += 1;
    }

    unsafe extern "C" fn last_error() -> *const c_char {
        b"native updater error\0".as_ptr().cast()
    }

    fn symbols() -> UpdaterSymbols {
        UpdaterSymbols {
            configure: Some(configure),
            request: Some(request),
            get_state: Some(get_state),
            get_events: Some(get_events),
            shutdown: Some(shutdown),
        }
    }

    fn bundle() -> BundlePaths {
        BundlePaths {
            exe_dir: "/app/quote\" and 雪/bin".into(),
            resources_dir: "/app/quote\" and 雪/Resources".into(),
        }
    }

    #[test]
    fn binding_is_lazy_and_only_passes_bundle_paths_to_core() {
        let _guard = TEST_LOCK.lock().unwrap();
        reset_fake();
        let api = UpdaterBinding::new(symbols(), &bundle());
        api.shutdown_if_configured();
        assert!(FAKE.lock().unwrap().as_ref().unwrap().calls.is_empty());
        let state = api.state(free, last_error).unwrap();
        assert!(!state.quit_ready);
        assert_eq!(state.approval.unwrap().id, "approval-1");
        let events = api.events(u64::MAX - 1, 37, free, last_error).unwrap();
        assert_eq!(events.next_sequence, u64::MAX);
        let fake = FAKE.lock().unwrap();
        let fake = fake.as_ref().unwrap();
        assert_eq!(fake.configured.len(), 1);
        let configuration = UpdaterJson::new(&fake.configured[0]).unwrap();
        assert_eq!(configuration.0.len(), 3);
        assert_eq!(configuration.schema().unwrap(), 1);
        assert_eq!(
            configuration.string("exeDir").unwrap(),
            bundle().exe_dir.to_str().unwrap()
        );
        assert_eq!(
            configuration.string("resourcesDir").unwrap(),
            bundle().resources_dir.to_str().unwrap()
        );
        assert!(fake.requests.is_empty());
        assert_eq!(fake.event_cursors, vec![(u64::MAX - 1, 37)]);
        assert_eq!(fake.freed, 2);
    }

    #[test]
    fn state_and_events_preserve_schema_types_and_approval_does_not_mean_quit_ready() {
        let state = UpdaterState::from_json(&state_json(false)).unwrap();
        assert_eq!(state.revision, u64::MAX);
        assert_eq!(
            state.operation_state,
            UpdaterOperationState::AwaitingApproval
        );
        assert!(state.update_info.update_ready);
        assert!(state.approval.is_some());
        assert!(!state.quit_ready);
        assert!(
            UpdaterState::from_json(&state_json(true))
                .unwrap()
                .quit_ready
        );
        assert_eq!(state.local_info.display_name.as_deref(), Some("Demo 雪"));
        assert_eq!(state.local_info.managed.unwrap().app_id, "app_1");
        assert_eq!(state.operations[0].operation_id, "prior-check");
        assert_eq!(
            state.operations[0].update_info.as_ref().unwrap().hash,
            "new"
        );
        let events = UpdaterEvents::from_json(events_json()).unwrap();
        assert!(events.overflow);
        assert_eq!(events.entries[0].timestamp, -123);
        let details = events.entries[0].details.as_ref().unwrap();
        assert_eq!(details.progress, Some(12.5));
        assert_eq!(details.bytes_downloaded, Some(u64::MAX));
        assert_eq!(details.exit_code, None);
        assert_eq!(details.used_patch_path, Some(true));
    }

    #[test]
    fn events_accept_operation_ids_omitted_by_the_core_serializer() {
        for operation_field in ["", "\"operationId\":null,"] {
            let source = format!(
                r#"{{"schemaVersion":1,"entries":[{{"sequence":1,{operation_field}"status":"idle","message":"Updater configured","timestamp":123}}],"nextSequence":1,"oldestSequence":1,"overflow":false}}"#
            );
            let events = UpdaterEvents::from_json(&source).unwrap();
            assert_eq!(events.entries[0].operation_id, None);
            assert_eq!(events.entries[0].details, None);
            assert_eq!(events.entries[0].status, "idle");
        }
    }

    #[test]
    fn requests_preserve_tokens_and_veto_without_quit_side_effects() {
        let _guard = TEST_LOCK.lock().unwrap();
        reset_fake();
        let api = UpdaterBinding::new(symbols(), &bundle());
        for request in [
            UpdaterRequest::Check,
            UpdaterRequest::Download,
            UpdaterRequest::RequestApply,
            UpdaterRequest::Reconcile,
        ] {
            assert!(api.request(request, free, last_error).unwrap().accepted);
        }
        api.request(
            UpdaterRequest::ApproveApply {
                operation_id: "operation\"雪",
                approval_id: "token\\\n",
                approved: false,
            },
            free,
            last_error,
        )
        .unwrap();
        api.request(
            UpdaterRequest::Cancel {
                operation_id: "operation\"雪",
            },
            free,
            last_error,
        )
        .unwrap();
        let fake = FAKE.lock().unwrap();
        let fake = fake.as_ref().unwrap();
        let actions: Vec<String> = fake
            .requests
            .iter()
            .map(|request| UpdaterJson::new(request).unwrap().string("action").unwrap())
            .collect();
        assert_eq!(
            actions,
            [
                "check",
                "download",
                "requestApply",
                "reconcile",
                "approveApply",
                "cancel"
            ]
        );
        let approval = UpdaterJson::new(&fake.requests[4]).unwrap();
        assert_eq!(approval.schema().unwrap(), 1);
        assert_eq!(approval.string("operationId").unwrap(), "operation\"雪");
        assert_eq!(approval.string("approvalId").unwrap(), "token\\\n");
        assert!(!approval.boolean("approved").unwrap());
        let cancel = UpdaterJson::new(&fake.requests[5]).unwrap();
        assert_eq!(cancel.string("operationId").unwrap(), "operation\"雪");
        assert_eq!(fake.freed, 6);
        assert!(!fake.calls.contains(&"shutdown"));
    }

    #[test]
    fn every_owned_response_is_freed_on_rejection_invalid_json_and_invalid_utf8() {
        let _guard = TEST_LOCK.lock().unwrap();
        reset_fake();
        let api = UpdaterBinding::new(symbols(), &bundle());
        let cases = [
            br#"{"schemaVersion":1,"accepted":false,"operationId":"busy-operation","error":"updater busy"}"#.to_vec(),
            b"{invalid".to_vec(),
            vec![0xff],
        ];
        for response in cases {
            FAKE.lock().unwrap().as_mut().unwrap().response = Some(response);
            assert!(api
                .request(UpdaterRequest::Check, free, last_error)
                .is_err());
        }
        assert_eq!(FAKE.lock().unwrap().as_ref().unwrap().freed, 3);
        FAKE.lock().unwrap().as_mut().unwrap().null_response = true;
        assert!(
            matches!(api.state(free, last_error), Err(UpdaterError::CoreFailure(message)) if message == "native updater error")
        );
        assert_eq!(FAKE.lock().unwrap().as_ref().unwrap().freed, 3);
    }

    #[test]
    fn missing_symbols_and_configuration_failures_do_not_start_operations() {
        let _guard = TEST_LOCK.lock().unwrap();
        reset_fake();
        let missing = UpdaterBinding::new(UpdaterSymbols::default(), &bundle());
        assert!(matches!(
            missing.state(free, last_error),
            Err(UpdaterError::Unavailable(_))
        ));
        assert!(matches!(
            missing.shutdown(),
            Err(UpdaterError::Unavailable(_))
        ));
        let mut incomplete_symbols = symbols();
        incomplete_symbols.shutdown = None;
        let incomplete = UpdaterBinding::new(incomplete_symbols, &bundle());
        assert!(
            matches!(incomplete.request(UpdaterRequest::Check, free, last_error), Err(UpdaterError::Unavailable(message)) if message.contains("updaterShutdown"))
        );
        assert!(FAKE.lock().unwrap().as_ref().unwrap().calls.is_empty());
        FAKE.lock().unwrap().as_mut().unwrap().configuration_fails = true;
        let api = UpdaterBinding::new(symbols(), &bundle());
        assert!(
            matches!(api.request(UpdaterRequest::Check, free, last_error), Err(UpdaterError::CoreFailure(message)) if message == "native updater error")
        );
        let fake = FAKE.lock().unwrap();
        let fake = fake.as_ref().unwrap();
        assert_eq!(fake.calls, vec!["configure"]);
        assert!(!api.lifecycle.lock().unwrap().configured);
    }

    #[test]
    fn shutdown_joins_core_and_next_use_reconfigures_without_implicit_requests() {
        let _guard = TEST_LOCK.lock().unwrap();
        reset_fake();
        let api = UpdaterBinding::new(symbols(), &bundle());
        api.state(free, last_error).unwrap();
        api.shutdown().unwrap();
        assert!(!api.lifecycle.lock().unwrap().configured);
        api.state(free, last_error).unwrap();
        api.shutdown().unwrap();
        let fake = FAKE.lock().unwrap();
        let fake = fake.as_ref().unwrap();
        assert_eq!(
            fake.calls,
            vec![
                "configure",
                "state",
                "free",
                "shutdown",
                "configure",
                "state",
                "free",
                "shutdown"
            ]
        );
        assert!(fake.requests.is_empty());
    }

    struct FixtureDir(PathBuf);

    impl FixtureDir {
        fn client(&self) -> Core {
            Core::load_bundle(BundlePaths {
                exe_dir: self.0.clone(),
                resources_dir: self.0.join("Resources"),
            })
            .unwrap()
        }
    }

    impl Drop for FixtureDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn load_fixture(extra_exports: &str) -> (FixtureDir, PathBuf, Core) {
        load_fixture_with_overrides(extra_exports, &[])
    }

    fn load_fixture_with_overrides(
        extra_exports: &str,
        overrides: &[&str],
    ) -> (FixtureDir, PathBuf, Core) {
        use std::process::Command;
        use std::time::{SystemTime, UNIX_EPOCH};

        let unique = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let directory = FixtureDir(std::env::temp_dir().join(format!(
            "electrobun-rust-updater-{}-{unique}",
            std::process::id()
        )));
        fs::create_dir_all(directory.0.join("Resources")).unwrap();
        let log = directory.0.join("calls.log");
        let c_file = directory.0.join("core_fixture.c");
        let library = directory.0.join(core_library_name());
        let mut source = format!(
            r#"
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <windows.h>
#define EB_EXPORT __declspec(dllexport)
#define fixture_strdup _strdup
static void record(const char *value) {{ FILE *f = _wfopen(L{log_path}, L"ab"); if (f) {{ fputs(value, f); fclose(f); }} }}
#else
#define EB_EXPORT __attribute__((visibility("default")))
#define fixture_strdup strdup
static void record(const char *value) {{ FILE *f = fopen({log_path}, "ab"); if (f) {{ fputs(value, f); fclose(f); }} }}
#endif
static const char *fixture_error = "";
EB_EXPORT const char *electrobun_core_last_error(void) {{ return fixture_error; }}
EB_EXPORT void setNextWebviewAllowedProtocols(bool views, bool app_data) {{ (void)views; (void)app_data; }}
typedef void (*Post)(uint32_t, const char *);
EB_EXPORT uint32_t createWebview(uint32_t window, uint32_t host, const char *renderer, const char *url,
    double x, double y, double w, double h, bool resize, const char *partition,
    uint32_t (*navigate)(uint32_t, const char *), void (*event)(uint32_t, const char *, const char *),
    Post bridge, Post host_bridge, Post internal, const char *secret, const char *preload, const char *root,
    bool sandbox, bool transparent, bool passthrough, bool spelling) {{
    if (!sandbox || *url || *preload || !*secret || event || bridge || host_bridge || internal) return 0;
    record("empty\n");
    return 71;
}}
EB_EXPORT void loadURLInWebView(uint32_t id, const char *url) {{
    if (id != 71 || strstr(url,"/fail")) {{ fixture_error="failed"; record("load-failed\n"); }}
    else record("load\n");
}}
EB_EXPORT void webviewRemove(uint32_t id) {{ fixture_error=""; record("remove-view\n"); }}
EB_EXPORT char *getPrimaryDisplay(void) {{ record("primary\n"); return "{{\"id\":7}}"; }}
EB_EXPORT char *getAllDisplays(void) {{ record("all\n"); return "[{{\"id\":7}}]"; }}
EB_EXPORT void setExitOnLastWindowClosed(bool enabled) {{ (void)enabled; }}
EB_EXPORT void setQuitRequestedHandler(void (*handler)(void)) {{ (void)handler; }}
EB_EXPORT void stopEventLoop(void) {{ record("quit\n"); }}
EB_EXPORT void forceExit(int code) {{ (void)code; record("force-exit\n"); }}
EB_EXPORT void freeCoreString(char *value) {{ record("free\n"); free(value); }}
EB_EXPORT bool updaterConfigure(const char *json) {{ (void)json; record("configure\n"); return true; }}
EB_EXPORT char *updaterRequest(const char *json) {{ (void)json; record("request\n"); return fixture_strdup({accepted}); }}
EB_EXPORT char *updaterGetState(void) {{ record("state\n"); return fixture_strdup({state}); }}
EB_EXPORT char *updaterGetEvents(uint64_t after, uint32_t limit) {{ (void)after; (void)limit; return fixture_strdup({events}); }}
EB_EXPORT void updaterShutdown(void) {{ record("shutdown\n"); }}
typedef void (*TrayHandler)(uint32_t, const char *);
static TrayHandler handlers[8];
static uint32_t next_tray = 3;
EB_EXPORT uint32_t createTray(const char *title, const char *image, bool is_template,
                              uint32_t width, uint32_t height, TrayHandler handler) {{
    if (next_tray >= 8 || width != 18 || height != 20) return 0;
    handlers[next_tray] = handler;
    record(handler ? "interactive\n" : "plain\n");
    return next_tray++;
}}
EB_EXPORT void removeTray(uint32_t id) {{
    record("remove\n");
    if (id < 8 && handlers[id]) handlers[id](id, "late");
}}
#ifdef _WIN32
BOOL WINAPI DllMain(HINSTANCE instance, DWORD reason, LPVOID reserved) {{
    (void)instance; (void)reserved;
    if (reason == DLL_PROCESS_DETACH) record("unload\n");
    return TRUE;
}}
#else
__attribute__((destructor)) static void fixture_unload(void) {{ record("unload\n"); }}
#endif
"#,
            log_path = json_string_literal(log.to_str().unwrap()),
            accepted = json_string_literal(ACCEPTED),
            state = json_string_literal(&state_json(false)),
            events = json_string_literal(events_json())
        );
        // The fixture supplies inert exports for the rest of the required GUI
        // ABI; updater and lifetime entry points above have their exact types.
        let sdk_source = include_str!("electrobun.rs");
        let table = sdk_source
            .split("let symbols = Symbols {")
            .nth(1)
            .unwrap()
            .split("\n        };")
            .next()
            .unwrap();
        let implemented = [
            "setNextWebviewAllowedProtocols",
            "createWebview",
            "loadURLInWebView",
            "webviewRemove",
            "electrobun_core_last_error",
            "getPrimaryDisplay",
            "getAllDisplays",
            "setExitOnLastWindowClosed",
            "setQuitRequestedHandler",
            "stopEventLoop",
            "forceExit",
            "freeCoreString",
            "createTray",
            "removeTray",
        ];
        for symbol in table
            .split(".symbol(\"")
            .skip(1)
            .map(|part| part.split('"').next().unwrap())
        {
            if !implemented.contains(&symbol) && !overrides.contains(&symbol) {
                source.push_str(&format!("EB_EXPORT void {symbol}(void) {{}}\n"));
            }
        }
        source.push_str(extra_exports);
        fs::write(&c_file, source).unwrap();
        // Pass the executable path directly so spaces work on every platform.
        // Darwin uses the system linker: the vendored Zig linker does not run
        // this fixture's C destructor at dlclose. Linux/Windows CI can use Zig.
        let zig = std::env::var_os("ELECTROBUN_TEST_ZIG")
            .filter(|_| !cfg!(target_os = "macos"));
        let mut compiler = if let Some(zig) = zig {
            let mut command = Command::new(zig);
            // Keep the fixture's lifetime independent of sanitizer runtimes.
            command.args(["cc", "-fno-sanitize=all"]);
            if cfg!(windows) {
                command.args([
                    "-target",
                    if cfg!(target_arch = "aarch64") {
                        "aarch64-windows-gnu"
                    } else {
                        "x86_64-windows-gnu"
                    },
                ]);
            }
            command
        } else {
            Command::new("cc")
        };
        compiler.arg(if cfg!(target_os = "macos") {
            "-dynamiclib"
        } else {
            "-shared"
        });
        if cfg!(unix) {
            compiler.arg("-fPIC");
        }
        let compiled = compiler
            .arg("-o")
            .arg(&library)
            .arg(&c_file)
            .output()
            .expect("cannot execute fixture C compiler; set ELECTROBUN_TEST_ZIG to a Zig executable");
        assert!(
            compiled.status.success(),
            "{}",
            String::from_utf8_lossy(&compiled.stderr)
        );
        let core = directory.client();
        (directory, log, core)
    }

    #[test]
    fn wgpu_context_failure_releases_only_owned_handles() {
        let (directory, log, core) = load_fixture_with_overrides(
            r#"
static int mode, instance, surface, adapter, device, queue;
EB_EXPORT void* wgpuCreateInstance(const void *unused) {
    fixture_error = "";
    return ++mode == 1 ? NULL : &instance;
}
EB_EXPORT void* wgpuCreateSurfaceForView(void *i, void *view) {
    return i == &instance && view && mode != 2 ? &surface : NULL;
}
EB_EXPORT void wgpuCreateAdapterDeviceMainThread(void *i, void *s, void *out) {
    void **pair = out;
    if (i != &instance || s != &surface) return;
    pair[0] = mode == 4 ? NULL : &adapter;
    pair[1] = mode == 3 ? NULL : &device;
    if (mode == 5) fixture_error = "request failed";
}
EB_EXPORT bool wgpuReleaseSurfaceForView(void *s) {
    fixture_error = "";
    if (mode == 3) return false;
    record(s == &surface ? "W" : "!");
    return true;
}
EB_EXPORT void wgpuSurfaceUnconfigure(void *s) { record(s == &surface ? "U" : "!"); }
EB_EXPORT void wgpuSurfaceRelease(void *s) { record(s == &surface ? "S" : "!"); }
EB_EXPORT void wgpuDeviceRelease(void *d) { record(d == &device ? "D" : "!"); }
EB_EXPORT void wgpuAdapterRelease(void *a) { record(a == &adapter ? "A" : "!"); }
EB_EXPORT void wgpuInstanceRelease(void *i) { record(i == &instance ? "I" : "!"); }
EB_EXPORT void* wgpuDeviceGetQueue(void *d) { return d == &device ? &queue : NULL; }
EB_EXPORT void wgpuQueueRelease(void *q) { record(q == &queue ? "Q" : "!"); }
"#,
            &[
                "wgpuCreateSurfaceForView",
                "wgpuCreateAdapterDeviceMainThread",
            ],
        );
        let lib = dynlib::DynamicLibrary::open(&directory.0.join(core_library_name())).unwrap();
        let native = WgpuNative {
            create_instance: lib.symbol("wgpuCreateInstance").unwrap(),
            device_get_queue: lib.symbol("wgpuDeviceGetQueue").unwrap(),
            _lib: lib,
        };
        let mut view = 0u8;
        let ptr = std::ptr::addr_of_mut!(view).cast();
        for trace in ["", "I", "USAI", "UWDI", "UWDAI"] {
            fs::write(&log, "").unwrap();
            let err = WgpuContext::create_for_view(&core, &native, ptr)
                .err()
                .unwrap();
            if trace == "UWDAI" {
                assert_eq!(err, "request failed");
            }
            assert_eq!(fs::read_to_string(&log).unwrap(), trace);
        }
        fs::write(&log, "").unwrap();
        let mut ctx = WgpuContext::create_for_view(&core, &native, ptr).unwrap();
        assert_eq!(ctx.view_ptr, ptr);
        assert!(!ctx.device_ptr.is_null());
        assert_eq!(fs::read_to_string(&log).unwrap(), "");
        for _ in 0..2 {
            let queue = ctx.get_queue(&native).unwrap();
            unsafe { native.release_queue(queue) };
        }
        unsafe {
            ctx.release(&core, &native);
            ctx.release(&core, &native);
        }
        assert!(ctx.view_ptr.is_null() && ctx.instance_ptr.is_null());
        assert!(ctx.surface_ptr.is_null() && ctx.adapter_ptr.is_null() && ctx.device_ptr.is_null());
        assert!(ctx.get_queue(&native).is_err());
        assert_eq!(fs::read_to_string(&log).unwrap(), "QQUWDAI");
    }

    #[test]
    fn sidecar_requests_bound_the_encoded_json_and_keep_argument_boundaries() {
        assert_eq!(
            sidecar_request("worker", &["", "a b", "雪\n\"\\\u{1}"], &[("TAG", "v\t1")]).unwrap(),
            r#"{"name":"worker","args":["","a b","雪\n\"\\\u0001"],"env":{"TAG":"v\t1"}}"#
        );
        let room = 65536 - sidecar_request("worker", &[""], &[]).unwrap().len();
        assert_eq!(
            sidecar_request("worker", &[&"a".repeat(room)], &[])
                .unwrap()
                .len(),
            65536
        );
        for request in [
            sidecar_request("worker", &[&"a".repeat(room + 1)], &[]),
            sidecar_request("worker", &[&"\"".repeat(room)], &[]),
            sidecar_request("worker", &["a\0b"], &[]),
            sidecar_request("worker", &[], &[("TAG", "v"), ("tag", "w")]),
        ] {
            assert_eq!(request, Err(SidecarError::InvalidArgument));
        }
    }

    #[test]
    fn sidecar_handles_preserve_partial_io_and_release_exactly_once() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
#define CHILD UINT64_C(8589934593)
static unsigned launches;
static bool closed, cancelled;
EB_EXPORT uint32_t electrobunSidecarStart(const uint8_t *req, uint32_t len, uint64_t *out) {
    const char expected[] = "{\"name\":\"worker\",\"args\":[\"a b\"],\"env\":{\"TAG\":\"1\"}}";
    if (len != sizeof(expected) - 1 || memcmp(req, expected, len)) return 2;
    *out = CHILD + launches++;
    return 0;
}
EB_EXPORT uint32_t electrobunSidecarReady(uint64_t id, uint32_t stream) {
    if (id == CHILD + 1 && cancelled) return 3;
    if (id != CHILD) return 6;
    if (stream == 0) return closed ? 9 : 0;
    if (stream == 1 && closed) return 0;
    return 5;
}
EB_EXPORT uint32_t electrobunSidecarRead(uint64_t id, uint32_t output, uint8_t *dst,
                                         uint32_t len, uint32_t *used) {
    if (id == CHILD + 1 && cancelled) return 3;
    if (id != CHILD || len < 2) return 5;
    if (!closed) return 8;
    if (output == 2) { dst[0] = 'E'; *used = 1; return 0; }
    if (output != 1) return 5;
    static bool drained;
    if (drained) return 9;
    dst[0] = 0; dst[1] = 255; *used = 2; drained = true; return 0;
}
EB_EXPORT uint32_t electrobunSidecarWrite(uint64_t id, const uint8_t *src, uint32_t len, uint32_t *used) {
    if (id != CHILD) return 6;
    if (closed) return 9;
    if (len == 1) return 8;
    if (len != 3 || src[0] != 0 || src[1] != 255) return 5;
    *used = 2; return 0;
}
EB_EXPORT uint32_t electrobunSidecarCloseInput(uint64_t id) {
    if (id != CHILD) return 6;
    closed = true; return 0;
}
EB_EXPORT uint32_t electrobunSidecarWait(uint64_t id, uint32_t ms, uint32_t *kind, uint32_t *code) {
    if (id == CHILD + 1 && cancelled) { *kind = 2; *code = 15; return 0; }
    if (id != CHILD || !ms) return 8;
    if (ms != 125 || !closed) return 5;
    *kind = 1; *code = 42; return 0;
}
EB_EXPORT uint32_t electrobunSidecarCancel(uint64_t id) {
    if (id != CHILD + 1) return 6;
    cancelled = true; return 0;
}
EB_EXPORT uint32_t electrobunSidecarRelease(uint64_t id) {
    record(id == CHILD ? "first\n" : id == CHILD + 1 ? "second\n" : "invalid\n");
    return 0;
}
"#,
        );
        use SidecarError::*;
        assert!(matches!(core.start_sidecar("other", &[], &[]), Err(Denied)));
        let spawn = || {
            core.start_sidecar("worker", &["a b"], &[("TAG", "1")])
                .unwrap()
        };
        let first = spawn();
        let second = spawn();
        let mut buf = [42; 4];
        assert_eq!(first.wait(0), Err(WouldBlock));
        assert_eq!(first.read_stdout(&mut buf), Err(WouldBlock));
        assert_eq!(first.write(&[]), Err(InvalidArgument));
        let input = [0, 255, 1];
        let used = first.write(&input).unwrap();
        assert_eq!(used, 2);
        assert_eq!(first.write(&input[used..]), Err(WouldBlock));
        first.wait_ready(SidecarStream::Stdin).unwrap();
        first.close_input().unwrap();
        assert_eq!(first.wait_ready(SidecarStream::Stdin), Err(Closed));
        assert_eq!(first.write(&input), Err(Closed));
        first.wait_ready(SidecarStream::Stdout).unwrap();
        assert_eq!(first.wait(125), Ok(SidecarExit::Exited(42)));
        assert_eq!(first.read_stdout(&mut buf), Ok(2));
        assert_eq!(buf, [0, 255, 42, 42]);
        assert_eq!(first.read_stdout(&mut buf), Err(Closed));
        assert_eq!(first.read_stderr(&mut buf), Ok(1));
        assert_eq!(buf[0], b'E');
        first.release().unwrap();
        second.cancel().unwrap();
        assert_eq!(second.wait_ready(SidecarStream::Stderr), Err(Cancelled));
        assert_eq!(second.read_stderr(&mut buf), Err(Cancelled));
        assert_eq!(second.wait(0), Ok(SidecarExit::Signaled(15)));
        drop(second);
        drop(core);
        assert_eq!(fs::read_to_string(log).unwrap(), "first\nsecond\nunload\n");
    }

    #[test]
    fn window_constraints_and_parent_statuses_are_forwarded() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, _log, core) = load_fixture(
            r#"
EB_EXPORT uint32_t electrobunSetWindowContentLimits(uint32_t id, double a, double b, double c, double d) {
    if (id != 42) return 6;
    if (a == 0 && b == 0 && c == 0 && d == 0) return 0;
    return a == 123.5 && b == 51 && c == 801 && d == 402.25 ? 0 : 5;
}
EB_EXPORT uint32_t electrobunSetWindowResizable(uint32_t id, bool enabled) {
    return id != 42 ? 6 : enabled ? 0 : 2;
}
EB_EXPORT uint32_t electrobunSetWindowParent(uint32_t child, uint32_t parent, bool modal) {
    if (child != 42) return 6;
    if (!parent) return modal ? 5 : 0;
    if (parent == 12 && modal) return 0;
    return 8;
}
"#,
        );
        core.set_window_content_limits(42, 123.5, 51., 801., 402.25)
            .unwrap();
        core.set_window_content_limits(42, 0., 0., 0., 0.).unwrap();
        assert_eq!(
            core.set_window_content_limits(42, 8., 0., 7., 0.),
            Err(DesktopError::InvalidArgument)
        );
        core.set_window_resizable(42, true).unwrap();
        assert_eq!(
            core.set_window_resizable(42, false),
            Err(DesktopError::Denied)
        );
        core.set_window_parent(42, 12, true).unwrap();
        core.set_window_parent(42, 0, false).unwrap();
        assert_eq!(
            core.set_window_parent(42, 13, true),
            Err(DesktopError::WouldBlock)
        );
        assert_eq!(
            core.set_window_parent(77, 12, false),
            Err(DesktopError::InvalidHandle)
        );
    }

    #[test]
    fn display_copy_retries_growth_but_only_falls_back_on_unavailable() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
static uint32_t mode;
EB_EXPORT void setMode(uint32_t value) { mode = value; }
EB_EXPORT uint32_t electrobunCopyDisplayJSON(uint32_t primary, uint8_t *dst, uint32_t cap, uint32_t *len) {
    if (mode == 1) return 1;
    if (mode == 2) { *len = 1048577; return 7; }
    if (mode == 3) { *len = cap + 1; return 0; }
    if (mode == 4) { *len = cap + 1; return 7; }
    if (mode == 5) { *len = 1; dst[0] = 255; return 0; }
    if (mode == 6) return 4;
    const char *json = primary ? "{\"id\":9,\"scaleFactor\":1.25}" : "[{\"id\":9},{\"id\":12}]";
    *len = primary ? (uint32_t)strlen(json) : 5000;
    if (cap < *len) return 7;
    memset(dst, ' ', *len);
    memcpy(dst, json, strlen(json));
    return 0;
}
"#,
        );
        let primary = core.get_primary_display().unwrap();
        assert_eq!((primary.id, primary.scale_factor), (9, 1.25));
        let all = core.get_all_displays().unwrap();
        assert_eq!((all.len(), all[1].id), (2, 12));
        let mode: unsafe extern "C" fn(u32) = core._lib.symbol("setMode").unwrap();
        for value in 2..=6 {
            unsafe { mode(value) };
            assert!(core.get_all_displays().is_err());
        }
        assert!(!log.exists());
        unsafe { mode(1) };
        assert_eq!(core.get_primary_display().unwrap().id, 7);
        assert_eq!(core.get_all_displays().unwrap()[0].id, 7);
        assert_eq!(fs::read_to_string(log).unwrap(), "primary\nall\n");
    }

    #[test]
    fn display_geometry_uses_an_index_and_display_local_backing_pixels() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, _log, core) = load_fixture(
            r#"
EB_EXPORT uint32_t electrobunBestDisplay(const double *d, uint32_t n, const double *r, uint32_t *i) {
    if (n == 0) return 1;
    if (n != 2 || d[5] != 1 || d[6] != -1024 || d[7] != 128 ||
        d[8] != 1024 || d[9] != 640 || d[10] != 1.5 || d[11] != 0) return 5;
    *i = r[0] == -1020 ? 1 : n;
    return 0;
}
EB_EXPORT uint32_t electrobunLogicalToPhysical(const double *d, const double *r, double *p) {
    for (int j = 0; j < 4; j++) p[j] = (r[j] - (j < 2 ? d[j] : 0)) * d[4];
    return 0;
}
EB_EXPORT uint32_t electrobunPhysicalToLogical(const double *d, const double *p, double *r) {
    for (int j = 0; j < 4; j++) r[j] = p[j] / d[4] + (j < 2 ? d[j] : 0);
    return 0;
}
"#,
        );
        let displays = [
            Display {
                is_primary: true,
                scale_factor: 2.,
                ..Display::default()
            },
            Display {
                id: 13,
                bounds: Rect::new(-1024., 128., 1024., 640.),
                scale_factor: 1.5,
                ..Display::default()
            },
        ];
        let rect = Rect::new(-1020., 127., 100.5, 20.);
        assert_eq!(core.best_display(&displays, rect), Ok(1));
        assert_eq!(core.best_display(&[], rect), Err(DesktopError::Unavailable));
        assert_eq!(
            core.best_display(&displays, Rect::default()),
            Err(DesktopError::InvalidResponse)
        );
        let pixel = core.logical_to_physical(&displays[1], rect).unwrap();
        assert_eq!(rect_values(pixel), [6., -1.5, 150.75, 30.]);
        let inverse = core.physical_to_logical(&displays[1], pixel).unwrap();
        assert_eq!(rect_values(inverse), rect_values(rect));
    }

    fn policy_options() -> WebviewOptions<'static> {
        let mut options = WebviewOptions::new(3, "https://app.example.org/start", Rect::default());
        options.secret_key =
            "0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31";
        options
    }

    fn test_policy() -> WebviewPolicy<'static> {
        WebviewPolicy {
            origin: "https://app.example.org",
            methods: &["getTheme"],
            grants: &[WebviewGrant::Camera],
        }
    }

    #[test]
    fn network_mock_checks_profile_scope_order_and_anonymous_counters() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
    static int configured;
    EB_EXPORT uint32_t electrobunConfigureSessionNetwork(const char *partition,const char *json){
        if(!strcmp(partition,"proxy"))return strcmp(json,"{\"proxy\":\"http://127.0.0.1:8080\"}")?5:1;
        if(strcmp(partition,"persist:work"))return 5;
        const char *expected="{\"rules\":[{\"origin\":\"https://app.test\",\"method\":\"GET\",\"action\":\"observe\"},"
            "{\"origin\":\"http://ads.test:8080\",\"action\":\"block\"},"
            "{\"origin\":\"https://api.test\",\"action\":\"setHeader\",\"name\":\"X-Electrobun-Client\",\"value\":\"desktop\"}]}";
        if(strcmp(json,expected))return 5;
        if(configured++)return 2;
        record("configured\n");
        return 0;
    }
    EB_EXPORT uint32_t electrobunReadSessionNetwork(const char *partition,uint8_t *dst,uint32_t cap,uint32_t *len){
        if(strcmp(partition,"persist:work")|| !configured)return 1;
        const char json[]="{\"matches\":[9007199254740991,null,0]}";
        *len=sizeof(json)-1;
        if(cap<*len)return 7;
        memcpy(dst,json,*len);return 0;
    }
    "#,
        );
        let rules = [
            NetworkRule {
                origin: "https://app.test",
                method: Some(NetworkMethod::Get),
                action: NetworkAction::Observe,
            },
            NetworkRule {
                origin: "http://ads.test:8080",
                method: None,
                action: NetworkAction::Block,
            },
            NetworkRule {
                origin: "https://api.test",
                method: None,
                action: NetworkAction::SetClient("desktop"),
            },
        ];
        let options = || SessionNetwork {
            proxy: None,
            rules: &rules,
        };
        core.configure_session_network("persist:work", options())
            .unwrap();
        assert_eq!(
            core.configure_session_network("persist:work", options()),
            Err(DesktopError::Denied)
        );
        assert_eq!(
            core.read_session_network("work"),
            Err(DesktopError::Unavailable)
        );
        assert_eq!(
            core.read_session_network("persist:work").unwrap(),
            [Some(MAX_SAFE_JSON_ID), None, Some(0)]
        );
        assert_eq!(
            core.configure_session_network(
                "proxy",
                SessionNetwork {
                    proxy: Some("http://127.0.0.1:8080"),
                    rules: &[]
                }
            ),
            Err(DesktopError::Unavailable)
        );
        drop(core);
        assert_eq!(fs::read_to_string(log).unwrap(), "configured\nunload\n");
    }

    #[test]
    fn network_rejects_aliases_credentials_and_invalid_rules_without_side_effects() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, _, core) = load_fixture("");
        for bad in [
            "default",
            "persist:system",
            "persist:private",
            "persist:",
            "Work",
            "a/b",
            "1abc",
            "a\0b",
        ] {
            assert_eq!(
                core.read_session_network(bad),
                Err(DesktopError::InvalidArgument)
            );
        }
        for proxy in [
            "http://user@proxy.test:8080",
            "https://proxy.test:443",
            "http://proxy.test",
            "http://proxy.test:0",
            "http://proxy.test:80/path",
        ] {
            assert!(SessionNetwork {
                proxy: Some(proxy),
                rules: &[]
            }
            .encode()
            .is_err());
        }
        let rule = NetworkRule {
            origin: "https://example.test",
            method: None,
            action: NetworkAction::SetChannel("preview"),
        };
        for bad in [
            NetworkRule {
                origin: "http://example.test",
                ..rule
            },
            NetworkRule {
                origin: "https://test:443",
                ..rule
            },
            NetworkRule {
                origin: "https://example.test/?q=x",
                ..rule
            },
            NetworkRule {
                action: NetworkAction::SetClient("invalid value"),
                ..rule
            },
        ] {
            assert!(SessionNetwork {
                proxy: None,
                rules: &[bad]
            }
            .encode()
            .is_err());
        }
        assert!(SessionNetwork {
            proxy: None,
            rules: &[rule; 65]
        }
        .encode()
        .is_err());
        for bad in [
            r#"{"matches":[-1]}"#,
            r#"{"matches":[9007199254740992]}"#,
            r#"{"matches":[0.5]}"#,
            r#"{"matches":[true]}"#,
        ] {
            assert!(network_matches(bad.as_bytes()).is_none());
        }
        assert_eq!(network_matches(br#"{"matches":[]}"#), Some(Vec::new()));
        assert_eq!(
            core.configure_session_network(
                "work",
                SessionNetwork {
                    proxy: None,
                    rules: &[rule]
                }
            ),
            Err(DesktopError::Unavailable)
        );
    }

    #[test]
    fn resource_mock_installs_before_load_and_delivers_ranges_with_backpressure() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
    #define REQ UINT64_C(9007199254740991)
    static void (*wake_io)(uint32_t);
    static int event,attempt;
    EB_EXPORT uint32_t electrobunInstallWebviewResources(uint32_t v,const char *origin,void (*wake)(uint32_t)) {
        record("install\n");
        if (v!=71 || strcmp(origin,"views://app") || !wake) return 5;
        static int installs;
        if (!installs++) return 1;
        wake_io=wake;event=1;wake(v);return 0;
    }
    EB_EXPORT uint32_t electrobunReadWebviewResourceEvent(uint32_t v,uint8_t *dst,uint32_t cap,uint32_t *len) {
        const char *json[]={NULL,
            "{\"kind\":\"request\",\"requestId\":9007199254740991,\"path\":\"doc/\\u96ea\",\"range\":\"bytes=4-5\"}",
            "{\"kind\":\"writable\",\"requestId\":9007199254740991}",
            "{\"kind\":\"cancelled\",\"requestId\":2}"};
        if (v!=71)return 6;
        if (!event)return 8;
        *len=(uint32_t)strlen(json[event]);
        if(cap<*len)return 7;
        memcpy(dst,json[event],*len);event=0;return 0;
    }
    EB_EXPORT uint32_t electrobunBeginWebviewResourceResponse(uint32_t v,uint64_t id,uint32_t status,const char *mime,
                                                             uint64_t total,uint64_t *offset,uint64_t *length) {
        if (v!=71 || status!=200 || strcmp(mime,"text/plain")) return 5;
        if (id==REQ && total==8) {*offset=4;*length=2;return 0;}
        if (id==2) {*offset=total;*length=1;return 0;}
        if (id==3) {*offset=*length=0;return 0;}
        return 6;
    }
    EB_EXPORT uint32_t electrobunWriteWebviewResource(uint32_t v,uint64_t id,const uint8_t *data,uint32_t len) {
        if(v!=71||id!=REQ||len!=2||data[0]!=0||data[1]!=255)return 5;
        if(!attempt++){event=2;wake_io(v);return 8;}
        return 0;
    }
    EB_EXPORT uint32_t electrobunCancelWebviewResource(uint32_t v,uint64_t id){
        if(v!=71||id!=2)return 6;
        event=3;wake_io(v);return 0;
    }
    "#,
        );
        use WebviewResourceEvent::*;
        static WAKES: AtomicUsize = AtomicUsize::new(0);
        extern "C" fn wake(view: u32) {
            if view == 71 {
                WAKES.fetch_add(1, Ordering::Relaxed);
            }
        }
        let options = || {
            let mut o = policy_options();
            o.renderer = Renderer::Cef;
            o.url = "views://app/index.html";
            o
        };
        assert!(matches!(
            core.create_resource_webview(options(), "views://app", wake),
            Err(DesktopError::Unavailable)
        ));
        let view = core
            .create_resource_webview(options(), "views://app", wake)
            .unwrap();
        let request_id = MAX_SAFE_JSON_ID;
        assert_eq!(
            view.read_event(),
            Ok(Request {
                request_id,
                path: "doc/雪".into(),
                range: "bytes=4-5".into()
            })
        );
        assert_eq!(view.read_event(), Err(DesktopError::WouldBlock));
        assert_eq!(
            view.begin_response(request_id, 200, "text/plain", 8),
            Ok(4..6)
        );
        assert_eq!(
            view.write(request_id, &[0, 255]),
            Err(DesktopError::WouldBlock)
        );
        assert_eq!(view.read_event(), Ok(Writable { request_id }));
        view.write(request_id, &[0, 255]).unwrap();
        assert_eq!(
            view.begin_response(2, 200, "text/plain", 8),
            Err(DesktopError::InvalidResponse)
        );
        assert_eq!(view.read_event(), Ok(Cancelled { request_id: 2 }));
        assert_eq!(view.begin_response(3, 200, "text/plain", 0), Ok(0..0));
        assert_eq!(
            view.begin_response(3, 416, "text/plain", 0),
            Err(DesktopError::InvalidArgument)
        );
        assert_eq!(view.write(3, &[]), Err(DesktopError::InvalidArgument));
        assert_eq!(WAKES.load(Ordering::Relaxed), 3);
        drop(view);
        drop(core);
        assert_eq!(
            fs::read_to_string(log).unwrap(),
            "empty\ninstall\nremove-view\nempty\ninstall\nload\nremove-view\nunload\n"
        );
    }

    #[test]
    fn resource_routes_match_cef_reservations() {
        // The standalone crate omits the repository's shared test vectors.
        let vectors = PathBuf::from("../zig");
        if !vectors.exists() {
            return;
        }
        let cases = fs::read_to_string(vectors.join("resource-routes.txt")).unwrap();
        for line in cases.lines() {
            let (mode, path) = line.split_once(' ').unwrap();
            let blocked =
                mode == "block" || (mode == "fold" && cfg!(any(windows, target_os = "macos")));
            assert_eq!(reserved_resource_route(path), blocked, "{path}");
        }
        assert!(!reserved_resource_route("/"));
        assert!(reserved_resource_route("/.\\__electrobun_resource"));
    }

    #[test]
    fn resource_routes_require_exact_bundled_origin_and_complete_support() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture("");
        extern "C" fn wake(_: u32) {}
        for url in [
            "https://app/start",
            "views://app.other/index",
            "views://app/__electrobun_resource/data",
        ] {
            let mut options = policy_options();
            options.url = url;
            assert!(matches!(
                core.create_resource_webview(options, "views://app", wake),
                Err(DesktopError::InvalidArgument)
            ));
        }
        let mut options = policy_options();
        options.url = "views://app/start";
        assert!(matches!(
            core.create_resource_webview(options, "views://app", wake),
            Err(DesktopError::Unavailable)
        ));
        drop(core);
        assert_eq!(fs::read_to_string(log).unwrap(), "unload\n");
    }

    #[test]
    fn policy_webview_is_empty_until_native_enforcement_and_removes_on_error() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
    static int calls, consumed, replied;
    EB_EXPORT uint32_t electrobunConfigureWebviewPolicy(uint32_t id, const char *json, void (*wake)(uint32_t)) {
        if (id != 71) return 6;
        record("configure-policy\n");
        if (!wake && !strcmp(json,"{\"origin\":\"views://app\",\"methods\":[],\"grants\":[\"geolocation\",\"microphone\"]}")) return 0;
        if (!wake || strcmp(json,"{\"origin\":\"https://app.example.org\",\"methods\":[\"getTheme\"],\"grants\":[\"camera\"]}")) return 5;
        if (!calls++) return 1;
        wake(id);
        return 0;
    }
    EB_EXPORT uint32_t electrobunReadWebviewRequest(uint32_t id, uint8_t *dst, uint32_t cap, uint32_t *len) {
        if (id != 71) return 6;
        if (consumed) return 8;
        *len = 34000;
        if (cap < *len) return 7;
        const char event[] = "{\"webviewId\":71,\"requestId\":9007199254740991,\"documentEpoch\":12,\"origin\":\"https://app.example.org\",\"method\":\"getTheme\",\"params\":{\"msg\":\"x\",\"n\":12345678901234567890}}";
        memset(dst, ' ', *len);
        memcpy(dst,event,sizeof(event)-1);
        consumed = 1;
        return 0;
    }
    EB_EXPORT uint32_t electrobunReplyWebviewRequest(uint32_t id,uint64_t req,bool success,const char *value) {
        if (id != 71 || req != UINT64_C(9007199254740991) || !success || strcmp(value,"\"light\"")) return 5;
        if (replied++) return 2;
        record("reply\n");
        return 0;
    }
    "#,
        );
        static WAKE: AtomicUsize = AtomicUsize::new(0);
        extern "C" fn wake(id: u32) {
            WAKE.store(id as usize, Ordering::Release);
        }
        assert!(matches!(
            core.create_policy_webview(policy_options(), test_policy(), Some(wake)),
            Err(DesktopError::Unavailable)
        ));
        let mut failed = policy_options();
        failed.url = "https://app.example.org/fail";
        assert!(matches!(
            core.create_policy_webview(failed, test_policy(), Some(wake)),
            Err(DesktopError::Failed)
        ));
        let view = core
            .create_policy_webview(policy_options(), test_policy(), Some(wake))
            .unwrap();
        assert_eq!(WAKE.load(Ordering::Acquire), view.id() as usize);
        let request = view.read_request().unwrap();
        assert_eq!(request.request_id, MAX_SAFE_JSON_ID);
        assert_eq!(request.document_epoch, 12);
        assert_eq!(request.method, "getTheme");
        assert_eq!(
            request.params_json,
            r#"{"msg":"x","n":12345678901234567890}"#
        );
        assert_eq!(view.read_request(), Err(DesktopError::WouldBlock));
        for bad in ["null null", "[1,]", "\0", &" ".repeat(32769)] {
            assert_eq!(
                view.reply(request.request_id, true, bad),
                Err(DesktopError::InvalidArgument)
            );
        }
        view.reply(request.request_id, true, r#""light""#).unwrap();
        assert_eq!(
            view.reply(request.request_id, true, r#""light""#),
            Err(DesktopError::Denied)
        );
        drop(view);
        let grants = WebviewPolicy {
            origin: "views://app",
            methods: &[],
            grants: &[WebviewGrant::Geolocation, WebviewGrant::Microphone],
        };
        let mut options = policy_options();
        options.url = "views://app/index.html";
        drop(core.create_policy_webview(options, grants, None).unwrap());
        drop(core);
        assert_eq!(
            fs::read_to_string(log).unwrap(),
            concat!(
                "empty\nconfigure-policy\nremove-view\n",
                "empty\nconfigure-policy\nload-failed\nremove-view\n",
                "empty\nconfigure-policy\nload\nreply\nremove-view\n",
                "empty\nconfigure-policy\nload\nremove-view\nunload\n",
            )
        );
    }

    #[test]
    fn policy_never_falls_back_to_legacy_channels_or_partial_symbols() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
EB_EXPORT uint32_t electrobunConfigureWebviewPolicy(uint32_t id, const char *json, void (*wake)(uint32_t)) {
    record("unexpected installation\n");
    return 0;
}
"#,
        );
        extern "C" fn wake(_: u32) {}
        assert!(matches!(
            core.create_policy_webview(policy_options(), test_policy(), Some(wake)),
            Err(DesktopError::Unavailable)
        ));
        assert!(matches!(
            core.create_policy_webview(policy_options(), test_policy(), None),
            Err(DesktopError::InvalidArgument)
        ));
        for i in 0..5 {
            let mut options = policy_options();
            match i {
                0 => options.sandbox = false,
                1 => options.preload = "legacy",
                2 => options.callbacks.host_bridge = Some(noop_webview_post_message),
                3 => options.callbacks.internal_bridge = Some(noop_webview_post_message),
                _ => options.allowed_protocols.app_data = true,
            }
            assert!(matches!(
                core.create_policy_webview(options, test_policy(), Some(wake)),
                Err(DesktopError::InvalidArgument)
            ));
        }
        drop(core);
        assert_eq!(fs::read_to_string(log).unwrap(), "unload\n");
    }

    #[test]
    fn policy_requests_reject_cross_view_unlisted_and_invalid_data() {
        let request = r#"{"webviewId":71,"requestId":1,"documentEpoch":9,"origin":"https://app.example.org","method":"getTheme","params":null}"#;
        let nested = |depth| format!("{}0{}", "[".repeat(depth), "]".repeat(depth));
        let decode = |event: &str| WebviewRequest::decode(71, &test_policy(), event.as_bytes());
        assert_eq!(
            decode(&request.replace("null", &nested(64)))
                .unwrap()
                .params_json,
            nested(64)
        );
        for bad in [
            request.replace("71", "72"),
            request.replace("app.example.org", "app.example.org.invalid"),
            request.replace("getTheme", "setTheme"),
            request.replace(":9", ":0"),
            request.replace(":1,", ":9007199254740992,"),
            request.replace("null", &nested(65)),
            request.replace("null", "null,\"method\":\"getTheme\""),
        ] {
            assert_eq!(decode(&bad), Err(DesktopError::InvalidResponse));
        }
    }

    #[test]
    fn webview_lifecycle_preserves_exact_values_and_rejects_corrupt_events() {
        use WebviewLifecyclePhase::*;
        let sample = r#"{"webviewId":42,"sequence":18446744073709551615,"navigationId":9007199254740993,"documentEpoch":0,"phase":"failed","url":"views://a/\u96ea","code":-2147483648,"reason":"network","future":true}"#;
        for (tag, phase) in [
            ("started", Started),
            ("redirected", Redirected),
            ("committed", Committed),
            ("finished", Finished),
            ("failed", Failed),
            ("blocked", Blocked),
            ("cancelled", Cancelled),
            ("renderer-gone", RendererGone),
            ("destroyed", Destroyed),
        ] {
            let mut json = sample.replace("failed", tag);
            if matches!(phase, RendererGone | Destroyed) {
                json = json.replace("9007199254740993", "0");
            }
            let event = WebviewLifecycleEvent::decode(42, json.as_bytes()).unwrap();
            assert_eq!(event.phase, phase);
            assert_eq!(event.code, i32::MIN);
            assert_eq!(event.url, "views://a/雪");
            assert_eq!(event.sequence, u64::MAX);
            assert_eq!(event.document_epoch, 0);
            assert_eq!(
                event.navigation_id,
                if matches!(phase, RendererGone | Destroyed) {
                    0
                } else {
                    9007199254740993
                }
            );
        }
        for invalid in [
            sample.replace("42", "43"),
            sample.replace("failed", "dom-ready"),
            sample.replace("9007199254740993", "0"),
            sample.replace("18446744073709551615", "0"),
            sample.replace("18446744073709551615", "18446744073709551616"),
            sample.replace("-2147483648", "-2147483649"),
            sample.replace("\"network\"", "null"),
            sample.replace("\"code\":", "\"code\":0,\"code\":"),
            sample.replace("\"url\"", "\"other\""),
        ] {
            assert_eq!(
                WebviewLifecycleEvent::decode(42, invalid.as_bytes()),
                Err(DesktopError::InvalidResponse)
            );
        }
    }

    #[test]
    fn webview_lifecycle_state_preserves_exact_values_and_rejects_incomplete_snapshots() {
        let sample = r#"{"webviewId":42,"sequence":18446744073709551615,"navigationId":0,"documentEpoch":9007199254740993,"loading":false,"rendererGone":true,"committedURL":"","future":true}"#;
        let decode = |json: &str| WebviewLifecycleState::decode(42, json.as_bytes());
        assert_eq!(
            decode(sample).unwrap(),
            WebviewLifecycleState {
                webview_id: 42,
                sequence: u64::MAX,
                navigation_id: 0,
                document_epoch: 9007199254740993,
                loading: false,
                renderer_gone: true,
                committed_url: String::new(),
            }
        );
        for invalid in [
            sample.replace("42", "43"),
            sample.replace("18446744073709551615", "0"),
            sample.replace("18446744073709551615", "18446744073709551616"),
            sample.replace("\"navigationId\":0,", ""),
            sample.replace("\"navigationId\":0", "\"navigationId\":3"),
            sample.replace("false", "true").replace(":0,", ":3,"),
            sample.replace("false", "\"false\""),
            sample.replace("\"rendererGone\":true,", ""),
            sample.replace("\"\"", "null"),
            sample.replace("\"future\"", "\"loading\""),
        ] {
            assert_eq!(decode(&invalid), Err(DesktopError::InvalidResponse));
        }
    }

    #[test]
    fn webview_lifecycle_state_does_not_subscribe_or_drain() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
    static void (*observer)(uint32_t);
    EB_EXPORT uint32_t electrobunSetWebviewLifecycleWakeHandler(void (*wake)(uint32_t)) {
        observer = wake;
        record(wake ? "subscribe\n" : "detach\n");
        return 0;
    }
    EB_EXPORT uint32_t electrobunReadWebviewLifecycleEvent(uint32_t id, uint8_t *dst, uint32_t cap, uint32_t *len) {
        static int drained;
        if (!observer) return 1;
        if (id != 42) return 6;
        if (drained++) return 8;
        const char json[] = "{\"webviewId\":42,\"sequence\":47,\"navigationId\":12,\"documentEpoch\":5,\"phase\":\"started\",\"url\":\"views://a/new\",\"code\":0,\"reason\":\"\"}";
        *len = sizeof(json)-1;
        if (cap < *len) return 7;
        memcpy(dst, json, *len);
        return 0;
    }
    EB_EXPORT uint32_t electrobunGetWebviewLifecycleState(uint32_t id, uint8_t *dst, uint32_t cap, uint32_t *len) {
        if (!observer) return 1;
        if (id == 9) return 8;
        if (id == 10) { *len = 32769; return 7; }
        if (id == 11) { *len = cap+1; return 0; }
        if (id != 42) return 6;
        const char json[] = "{\"webviewId\":42,\"sequence\":47,\"navigationId\":12,\"documentEpoch\":5,\"loading\":true,\"rendererGone\":false,\"committedURL\":\"views://a/\\u96ea\"}";
        *len = 32768;
        if (cap < *len) return 7;
        memset(dst, ' ', *len);
        memcpy(dst, json, sizeof(json)-1);
        return 0;
    }
    "#,
        );
        extern "C" fn wake(_: u32) {}
        let snapshot = |id| core.get_webview_lifecycle_state(id);
        assert_eq!(snapshot(42), Err(DesktopError::Unavailable));
        core.set_webview_lifecycle_wake_handler(Some(wake)).unwrap();
        let expected = WebviewLifecycleState {
            webview_id: 42,
            sequence: 47,
            navigation_id: 12,
            document_epoch: 5,
            loading: true,
            renderer_gone: false,
            committed_url: "views://a/雪".to_string(),
        };
        assert_eq!(snapshot(42).unwrap(), expected);
        let event = core.read_webview_lifecycle_event(42).unwrap();
        assert_eq!(event.sequence, expected.sequence);
        assert_eq!(event.url, "views://a/new");
        assert_eq!(
            core.read_webview_lifecycle_event(42),
            Err(DesktopError::WouldBlock)
        );
        assert_eq!(snapshot(42).unwrap(), expected);
        assert_eq!(snapshot(0), Err(DesktopError::InvalidArgument));
        assert_eq!(snapshot(7), Err(DesktopError::InvalidHandle));
        assert_eq!(snapshot(9), Err(DesktopError::WouldBlock));
        for id in [10, 11] {
            assert_eq!(snapshot(id), Err(DesktopError::InvalidResponse));
        }
        core.set_webview_lifecycle_wake_handler(None).unwrap();
        assert_eq!(snapshot(42), Err(DesktopError::Unavailable));
        drop(core);
        assert_eq!(
            fs::read_to_string(log).unwrap(),
            "subscribe\ndetach\nunload\n"
        );
    }

    #[test]
    fn webview_lifecycle_drains_growth_and_detaches_before_unloading() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
    static void (*observer)(uint32_t);
    EB_EXPORT uint32_t electrobunSetWebviewLifecycleWakeHandler(void (*wake)(uint32_t)) {
        if (wake && observer && wake != observer) return 8;
        observer = wake;
        record(wake ? "subscribe\n" : "detach\n");
        if (wake) wake(42);
        return 0;
    }
    EB_EXPORT uint32_t electrobunReadWebviewLifecycleEvent(uint32_t id, uint8_t *dst, uint32_t cap, uint32_t *len) {
        static int done;
        if (!observer) return 1;
        if (id == 9) return 8;
        if (id == 10) { *len = 32769; return 7; }
        if (id == 11) { *len = cap+1; return 0; }
        if (id != 42 || done) return 6;
        if (cap < 4096) { *len = 3000; return 7; }
        const char json[] = "{\"webviewId\":42,\"sequence\":33,\"navigationId\":0,\"documentEpoch\":4,\"phase\":\"destroyed\",\"url\":\"\",\"code\":0,\"reason\":\"\"}";
        memset(dst, ' ', 4096);
        memcpy(dst,json,sizeof(json)-1);
        *len = 4096;
        done = 1;
        return 0;
    }
    "#,
        );
        static VIEW: AtomicUsize = AtomicUsize::new(0);
        extern "C" fn wake(view: u32) {
            VIEW.store(view as usize, Ordering::Release);
        }
        extern "C" fn replacement(_: u32) {}
        assert_eq!(
            core.read_webview_lifecycle_event(42),
            Err(DesktopError::Unavailable)
        );
        core.set_webview_lifecycle_wake_handler(Some(wake)).unwrap();
        assert_eq!(VIEW.load(Ordering::Acquire), 42);
        // A Core with the event stream but no state export still delivers events.
        assert_eq!(
            core.get_webview_lifecycle_state(42),
            Err(DesktopError::Unavailable)
        );
        let event = core.read_webview_lifecycle_event(42).unwrap();
        assert_eq!(event.phase, WebviewLifecyclePhase::Destroyed);
        assert_eq!(event.sequence, 33);
        assert_eq!(
            core.read_webview_lifecycle_event(42),
            Err(DesktopError::InvalidHandle)
        );
        assert_eq!(
            core.read_webview_lifecycle_event(9),
            Err(DesktopError::WouldBlock)
        );
        for view in [10, 11] {
            assert_eq!(
                core.read_webview_lifecycle_event(view),
                Err(DesktopError::InvalidResponse)
            );
        }
        core.set_webview_lifecycle_wake_handler(None).unwrap();
        core.set_webview_lifecycle_wake_handler(Some(wake)).unwrap();
        assert_eq!(
            core.set_webview_lifecycle_wake_handler(Some(replacement)),
            Err(DesktopError::WouldBlock)
        );
        drop(core);
        assert_eq!(
            fs::read_to_string(log).unwrap(),
            "subscribe\ndetach\nsubscribe\ndetach\nunload\n"
        );
    }

    #[test]
    fn webview_lifecycle_requires_native_reader_before_subscribing() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
    EB_EXPORT uint32_t electrobunSetWebviewLifecycleWakeHandler(void (*wake)(uint32_t)) {
        record("unexpected subscription\n");
        return 0;
    }
    "#,
        );
        extern "C" fn wake(_: u32) {}
        assert_eq!(
            core.set_webview_lifecycle_wake_handler(Some(wake)),
            Err(DesktopError::Unavailable)
        );
        assert_eq!(
            core.read_webview_lifecycle_event(1),
            Err(DesktopError::Unavailable)
        );
        drop(core);
        assert_eq!(fs::read_to_string(log).unwrap(), "unload\n");
    }

    #[test]
    fn power_mock_preserves_unknown_values_and_detaches_before_inhibitor_cleanup() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
    typedef void (*PowerWake)(uint32_t,uint32_t,uint32_t,uint32_t);
    static PowerWake observer;
    EB_EXPORT uint32_t electrobunSetPowerEventHandler(PowerWake wake) {
        if (observer && wake) return 4;
        observer=wake;record(wake?"attach\n":"detach\n");return 0;
    }
    EB_EXPORT void emitPower(void) {if (observer) observer(1,32|16|8|4|2|1,16|2,0);}
    EB_EXPORT uint32_t electrobunGetPowerState(uint32_t *available,uint32_t *flags,uint32_t *percent){
        *available=1;*flags=1;*percent=0;return 0;
    }
    EB_EXPORT uint32_t electrobunAcquireSleepInhibitor(uint32_t kind,const char *reason,uint64_t *token) {
        if (strcmp(reason,"test")) return 5;
        *token=UINT64_C(8589934592)+kind;
        record("acquire\n");return 0;
    }
    EB_EXPORT uint32_t electrobunReleaseSleepInhibitor(uint64_t token) {
        record("release\n");
        return token==UINT64_C(8589934593)?4:0;
    }
    EB_EXPORT uint32_t electrobunReleaseAllSleepInhibitors(void) {record("release-all\n");return 0;}
    "#,
        );
        static EVENT: Mutex<Option<PowerEvent>> = Mutex::new(None);
        extern "C" fn wake(event: u32, available: u32, flags: u32, percent: u32) {
            if let Ok(mut value) = EVENT.try_lock() {
                *value = PowerEvent::from_raw(event, available, flags, percent).ok();
            }
        }
        core.set_power_event_handler(Some(wake)).unwrap();
        assert_eq!(
            core.get_power_state().unwrap(),
            PowerState {
                source: Some(PowerSource::External),
                ..Default::default()
            }
        );
        assert_eq!(EVENT.lock().unwrap().take(), None);
        assert_eq!(
            core.set_power_event_handler(Some(wake)),
            Err(DesktopError::Failed)
        );
        let emit: unsafe extern "C" fn() = core._lib.symbol("emitPower").unwrap();
        unsafe { emit() };
        assert_eq!(
            EVENT.lock().unwrap().take(),
            Some(PowerEvent::WillSleep(PowerState {
                source: Some(PowerSource::Battery),
                battery_present: Some(true),
                charging: Some(false),
                battery_percent: Some(0),
                session_locked: Some(true),
                supports_sleep_wake_events: true,
            }))
        );
        use SleepInhibitorKind::*;
        let first = core.acquire_sleep_inhibitor(IdleSystem, "test").unwrap();
        assert_eq!(first.release(), Err(DesktopError::Failed));
        drop(
            core.acquire_sleep_inhibitor(IdleSystemAndDisplay, "test")
                .unwrap(),
        );
        mem::forget(core.acquire_sleep_inhibitor(IdleSystem, "test").unwrap());
        drop(core);
        assert_eq!(
            fs::read_to_string(log).unwrap(),
            "attach\nacquire\nrelease\nacquire\nrelease\nacquire\ndetach\nrelease\nunload\n"
        );
    }

    #[test]
    fn power_replacement_survives_displaced_client_teardown() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (dir, log, first) = load_fixture(
            r#"
    typedef void (*PowerWake)(uint32_t,uint32_t,uint32_t,uint32_t);
    static PowerWake observer;
    EB_EXPORT uint32_t electrobunSetPowerEventHandler(PowerWake wake) {
        observer=wake;
        record(wake?"attach\n":"detach\n");
        return 0;
    }
    EB_EXPORT void emitPower(void) {if (observer) observer(0,0,0,0);}
    "#,
        );
        let second = dir.client();
        static EVENTS: AtomicUsize = AtomicUsize::new(0);
        extern "C" fn wake(_: u32, _: u32, _: u32, _: u32) {
            EVENTS.fetch_add(1, Ordering::Relaxed);
        }
        // Even identical callback addresses can belong to different clients.
        first.set_power_event_handler(Some(wake)).unwrap();
        second.set_power_event_handler(Some(wake)).unwrap();
        let emit: unsafe extern "C" fn() = second._lib.symbol("emitPower").unwrap();
        drop(first);
        unsafe { emit() };
        assert_eq!(EVENTS.load(Ordering::Relaxed), 1);
        drop(second);
        assert_eq!(
            fs::read_to_string(log).unwrap(),
            "attach\nattach\ndetach\nunload\n"
        );
    }

    #[test]
    fn power_failed_replacement_finishes_reentrant_owner_teardown() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (dir, log, first) = load_fixture(
            r#"
    typedef void (*PowerWake)(uint32_t,uint32_t,uint32_t,uint32_t);
    static PowerWake observer;
    EB_EXPORT uint32_t electrobunSetPowerEventHandler(PowerWake wake) {
        if (observer && wake) {
            wake(0,0,0,0);
            record("reject\n");
            return 4;
        }
        observer=wake;
        record(wake?"attach\n":"detach\n");
        return 0;
    }
    "#,
        );
        let second = dir.client();
        static FIRST: Mutex<Option<Core>> = Mutex::new(None);
        static BUSY: AtomicBool = AtomicBool::new(false);
        extern "C" fn wake(_: u32, _: u32, _: u32, _: u32) {
            if let Some(first) = FIRST.lock().unwrap().take() {
                BUSY.store(
                    first.set_power_event_handler(None) == Err(DesktopError::WouldBlock),
                    Ordering::Relaxed,
                );
            }
        }
        first.set_power_event_handler(Some(wake)).unwrap();
        *FIRST.lock().unwrap() = Some(first);
        second.set_power_event_handler(None).unwrap();
        assert_eq!(
            second.set_power_event_handler(Some(wake)),
            Err(DesktopError::Failed)
        );
        assert!(BUSY.load(Ordering::Relaxed));
        drop(second);
        assert_eq!(
            fs::read_to_string(log).unwrap(),
            "attach\nreject\ndetach\nunload\n"
        );
    }

    #[test]
    fn power_clients_release_only_their_successfully_acquired_tokens() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (dir, log, owner) = load_fixture(
            r#"
    static unsigned active;
    EB_EXPORT uint32_t electrobunAcquireSleepInhibitor(uint32_t kind,const char *reason,uint64_t *token) {
        *token=kind;
        if (!strcmp(reason,"deny")) return 4;
        active |= kind;
        return 0;
    }
    EB_EXPORT uint32_t electrobunReleaseSleepInhibitor(uint64_t token) {
        if (!(active & token)) return 6;
        active &= ~token;
        record(token==1?"first\n":"second\n");
        return 0;
    }
    EB_EXPORT uint32_t electrobunReleaseAllSleepInhibitors(void) {
        active=0;
        record("global\n");
        return 0;
    }
    "#,
        );
        use SleepInhibitorKind::*;
        let first = owner.acquire_sleep_inhibitor(IdleSystem, "first").unwrap();
        assert!(matches!(
            dir.client().acquire_sleep_inhibitor(IdleSystem, "deny"),
            Err(DesktopError::Failed)
        ));
        let other = dir.client();
        mem::forget(
            other
                .acquire_sleep_inhibitor(IdleSystemAndDisplay, "second")
                .unwrap(),
        );
        drop(other);
        first.release().unwrap();
        drop(owner);
        assert_eq!(fs::read_to_string(log).unwrap(), "second\nfirst\nunload\n");
    }

    #[test]
    fn power_requires_complete_inhibitor_abi_and_valid_reason() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
    EB_EXPORT uint32_t electrobunAcquireSleepInhibitor(uint32_t kind,const char *reason,uint64_t *token){
        record("unexpected acquisition\n");return 4;
    }
    EB_EXPORT uint32_t electrobunReleaseSleepInhibitor(uint64_t token){return 0;}
    "#,
        );
        use SleepInhibitorKind::*;
        for reason in ["", "a\0b", &"é".repeat(128)] {
            assert!(matches!(
                core.acquire_sleep_inhibitor(IdleSystem, reason),
                Err(DesktopError::InvalidArgument)
            ));
        }
        assert!(matches!(
            core.acquire_sleep_inhibitor(IdleSystem, "reason"),
            Err(DesktopError::Unavailable)
        ));
        assert_eq!(core.get_power_state(), Err(DesktopError::Unavailable));
        assert_eq!(
            core.set_power_event_handler(None),
            Err(DesktopError::Unavailable)
        );
        assert_eq!(
            PowerEvent::from_raw(2, 0, 0, 0),
            Ok(PowerEvent::DidWake(PowerState::default()))
        );
        assert_eq!(
            PowerEvent::from_raw(0, 8, 0, 101),
            Err(DesktopError::InvalidResponse)
        );
        drop(core);
        assert_eq!(fs::read_to_string(log).unwrap(), "unload\n");
    }

    #[test]
    fn appearance_preserves_unknown_fields_and_transparent_black() {
        assert_eq!(
            SystemAppearance::from_raw(0x80, 0xff, 0xffffffff),
            SystemAppearance::default()
        );
        assert_eq!(
            SystemAppearance::from_raw(0xf, 0, 0),
            SystemAppearance {
                color_scheme: Some(SystemColorScheme::Light),
                accent_rgba: Some(0),
                high_contrast: Some(false),
                reduced_motion: Some(false),
            }
        );
    }

    #[test]
    fn appearance_observer_delivers_changes_only_and_unregisters_before_unload() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
    typedef void (*Appearance)(uint32_t,uint32_t,uint32_t);
    static Appearance appearance;
    EB_EXPORT uint32_t electrobunGetSystemAppearance(uint32_t *available,uint32_t *flags,uint32_t *accent) {
        static int sample;
        if (!available || !flags || !accent) return 5;
        *available=11; *flags=9; *accent=0x8248f27a;
        return sample++ ? 1 : 0;
    }
    EB_EXPORT uint32_t electrobunSetSystemAppearanceChangeHandler(Appearance handler) {
        if (handler && appearance && appearance != handler) return 4;
        appearance=handler;
        record(handler ? "watch\n" : "detach\n");
        return 0;
    }
    EB_EXPORT void emitAppearance(void) { if (appearance) appearance(5,4,0); }
    "#,
        );
        static CHANGE: Mutex<Option<SystemAppearance>> = Mutex::new(None);
        extern "C" fn wake(available: u32, flags: u32, accent: u32) {
            if let Ok(mut change) = CHANGE.try_lock() {
                *change = Some(SystemAppearance::from_raw(available, flags, accent));
            }
        }
        extern "C" fn other(_: u32, _: u32, _: u32) {}
        let emit: unsafe extern "C" fn() = core._lib.symbol("emitAppearance").unwrap();
        core.set_system_appearance_change_handler(Some(wake))
            .unwrap();
        assert_eq!(
            core.get_system_appearance().unwrap(),
            SystemAppearance {
                color_scheme: Some(SystemColorScheme::Dark),
                accent_rgba: Some(0x8248f27a),
                high_contrast: None,
                reduced_motion: Some(true),
            }
        );
        assert_eq!(core.get_system_appearance(), Err(DesktopError::Unavailable));
        assert_eq!(CHANGE.lock().unwrap().take(), None);
        unsafe { emit() };
        assert_eq!(
            CHANGE.lock().unwrap().take(),
            Some(SystemAppearance {
                color_scheme: Some(SystemColorScheme::Light),
                high_contrast: Some(true),
                ..Default::default()
            })
        );
        core.set_system_appearance_change_handler(None).unwrap();
        unsafe { emit() };
        assert_eq!(CHANGE.lock().unwrap().take(), None);
        core.set_system_appearance_change_handler(Some(wake))
            .unwrap();
        assert_eq!(
            core.set_system_appearance_change_handler(Some(other)),
            Err(DesktopError::Failed)
        );
        unsafe { emit() };
        assert!(CHANGE.lock().unwrap().take().is_some());
        drop(core);
        assert_eq!(
            fs::read_to_string(log).unwrap(),
            "watch\ndetach\nwatch\ndetach\nunload\n"
        );
    }

    #[test]
    fn display_subscription_survives_failed_replacement_and_detaches_on_drop() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
static void (*observer)(void);
EB_EXPORT uint32_t electrobunSetDisplayChangeHandler(void (*wake)(void)) {
    if (wake && observer) return 8;
    observer = wake;
    record(wake ? "observe\n" : "detach\n");
    return 0;
}
EB_EXPORT void signalDisplay(void) { if (observer) observer(); }
"#,
        );
        static WAKES: AtomicUsize = AtomicUsize::new(0);
        extern "C" fn wake() {
            WAKES.fetch_add(1, Ordering::Relaxed);
        }
        let signal: unsafe extern "C" fn() = core._lib.symbol("signalDisplay").unwrap();
        core.set_display_change_handler(Some(wake)).unwrap();
        assert_eq!(WAKES.load(Ordering::Relaxed), 0);
        assert_eq!(
            core.set_display_change_handler(Some(wake)),
            Err(DesktopError::WouldBlock)
        );
        unsafe { signal() };
        core.set_display_change_handler(None).unwrap();
        unsafe { signal() };
        assert_eq!(WAKES.load(Ordering::Relaxed), 1);
        core.set_display_change_handler(Some(wake)).unwrap();
        drop(core);
        assert_eq!(
            fs::read_to_string(log).unwrap(),
            "observe\ndetach\nobserve\ndetach\nunload\n"
        );
    }

    #[test]
    fn older_desktop_core_uses_legacy_getters_without_new_symbols() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture("");
        assert_eq!(core.get_system_appearance(), Err(DesktopError::Unavailable));
        assert_eq!(
            core.set_system_appearance_change_handler(None),
            Err(DesktopError::Unavailable)
        );
        assert_eq!(core.get_primary_display().unwrap().id, 7);
        assert_eq!(core.get_all_displays().unwrap()[0].id, 7);
        assert_eq!(
            core.set_display_change_handler(None),
            Err(DesktopError::Unavailable)
        );
        assert_eq!(
            core.set_window_parent(1, 0, false),
            Err(DesktopError::Unavailable)
        );
        assert_eq!(
            core.set_window_resizable(1, false),
            Err(DesktopError::Unavailable)
        );
        assert_eq!(
            core.set_window_content_limits(1, 0., 0., 0., 0.),
            Err(DesktopError::Unavailable)
        );
        assert_eq!(
            core.best_display(&[], Rect::default()),
            Err(DesktopError::Unavailable)
        );
        assert_eq!(fs::read_to_string(log).unwrap(), "primary\nall\n");
    }

    #[test]
    fn secret_mock_observes_disjoint_binary_buffers_and_one_fetch() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
    EB_EXPORT uint32_t electrobunSecret(uint32_t op,const uint8_t *key,uint32_t size,
                                        uint8_t *bytes,uint32_t len,uint32_t *used) {
        if (!used || !key || size != 3 || memcmp(key,"abc",3) || key == bytes) return 5;
        *used=0;
        if (op == 1) {
            if (!bytes || len != 2048) return 5;
            record("get\n");
            bytes[0]=0; bytes[1]=255; bytes[2]=0;
            *used=3;
            return 0;
        }
        if (op == 2) {
            if (!bytes || !((len == 3 && !memcmp(bytes,key,3)) ||
                (len == 2048 && bytes[0] == 255 && !bytes[1] && bytes[2047] == 128))) return 5;
            record("set\n");
            return 0;
        }
        if (op == 3 && !bytes && !len) {
            record("delete\n");
            return 0;
        }
        return 5;
    }
    "#,
        );
        let key = "abc";
        core.set_secret(key, key.as_bytes()).unwrap();
        let mut binary = [0; SECRET_LIMIT];
        binary[0] = 255;
        binary[2047] = 128;
        core.set_secret(key, &binary).unwrap();
        wipe_secret(&mut binary);
        assert!(binary.iter().all(|&b| b == 0));
        let result = core.get_secret(key).unwrap();
        assert!(result.as_ref() == [0, 255, 0]);
        drop(result);
        core.delete_secret(key).unwrap();
        drop(core);
        assert_eq!(
            fs::read_to_string(log).unwrap(),
            "set\nset\nget\ndelete\nunload\n"
        );
    }

    #[test]
    fn secret_mock_maps_service_status_without_exposing_failed_output() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, _, core) = load_fixture(
            r#"
    EB_EXPORT uint32_t electrobunSecret(uint32_t op,const uint8_t *key,uint32_t size,
                                        uint8_t *bytes,uint32_t len,uint32_t *used) {
        if (bytes) memset(bytes,0xa5,len);
        *used=op==1?len:0;
        switch (key[0]) {
            case 'a': return 1;
            case 'b': return 2;
            case 'c': return 3;
            case 'd': return 4;
            case 'e': return 5;
            case 'f': return 8;
            case 'g': return 10;
            case 'h': return 11;
            case 'i': return 255;
            case 'j': *used=0; return 0;
            case 'k': *used=len+1; return 0;
            default: return 0;
        }
    }
    "#,
        );
        use SecretError::*;
        for (key, status) in [
            ("a", Unavailable),
            ("b", Denied),
            ("c", Cancelled),
            ("d", Failed),
            ("e", InvalidArgument),
            ("f", WouldBlock),
            ("g", NotFound),
            ("h", Locked),
            ("i", Failed),
            ("j", Failed),
            ("k", Failed),
        ] {
            assert_eq!(core.get_secret(key).err(), Some(status));
        }
        assert_eq!(core.delete_secret("g"), Err(NotFound));
        assert_eq!(core.delete_secret("k"), Err(Failed));
        assert_eq!(core.set_secret("k", &[0]), Err(Failed));
        assert_eq!(
            core.get_secret(&"é".repeat(128)).unwrap().as_ref().len(),
            SECRET_LIMIT
        );
    }

    #[test]
    fn secret_limits_apply_before_optional_lookup() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, _, core) = load_fixture("");
        use SecretError::*;
        for key in ["", "a\0b", &"é".repeat(129)] {
            assert_eq!(core.get_secret(key).err(), Some(InvalidArgument));
            assert_eq!(core.delete_secret(key), Err(InvalidArgument));
        }
        assert_eq!(core.set_secret("a", &[]), Err(InvalidArgument));
        assert_eq!(
            core.set_secret("a", &[0; SECRET_LIMIT + 1]),
            Err(InvalidArgument)
        );
        assert_eq!(core.get_secret("a").err(), Some(Unavailable));
        assert_eq!(core.set_secret("a", &[0]), Err(Unavailable));
        assert_eq!(core.delete_secret("a"), Err(Unavailable));
    }

    #[test]
    fn encoded_images_use_one_call_and_discard_tentative_output_on_failure() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
    typedef uint32_t (*ImageSink)(void *, const uint8_t *, uint32_t);
    EB_EXPORT uint32_t electrobunImageCreate(const uint8_t *b,uint32_t n,uint32_t w,uint32_t h,uint32_t s,uint32_t *id) {
        *id=17;return 0;
    }
    EB_EXPORT uint32_t electrobunImageCopyTo(uint32_t id,uint32_t format,uint32_t quality,void *ctx,ImageSink sink){
        if(id!=17||!ctx||!sink)return 5;
        if(format==2 && quality==0){
            uint8_t data[]={137,80,78,71,13,10,26,10,13};
            record("png\n");
            uint32_t status=sink(ctx,data,sizeof(data));
            memset(data,0,sizeof(data));
            return status;
        }
        if(format!=3)return 5;
        uint8_t data[]={255,216,255,217};
        switch(quality){
            case 80: record("jpeg\n");return sink(ctx,data,sizeof(data));
            case 81: if(sink(ctx,data,sizeof(data)))return 5;return 4;
            case 82: return sink(ctx,data,33554433);
            case 83: return 1;
            case 84: return 0;
            case 85: sink(ctx,data,sizeof(data));sink(ctx,data,sizeof(data));return 0;
            case 86: return sink(ctx,NULL,sizeof(data));
            case 87: return sink(ctx,data,0);
            case 88: return sink(ctx,data+1,3);
            default: return 5;
        }
    }
    EB_EXPORT uint32_t electrobunImageCopy(uint32_t id,uint32_t format,uint32_t quality,uint8_t *dst,uint32_t cap,uint32_t *used){
        record("unexpected legacy copy\n");return 4;
    }
    EB_EXPORT uint32_t electrobunImageRelease(uint32_t id){record("release\n");return 0;}
    "#,
        );
        use DesktopError::*;
        let image = core
            .create_image_rgba(
                &[0; 4],
                ImageInfo {
                    width: 1,
                    height: 1,
                    scale: 1000,
                },
            )
            .unwrap();
        assert_eq!(
            image.copy(ImageFormat::Png).unwrap(),
            [137, 80, 78, 71, 13, 10, 26, 10, 13]
        );
        let jpeg = |quality| image.copy(ImageFormat::Jpeg { quality });
        assert_eq!(jpeg(80).unwrap(), [255, 216, 255, 217]);
        assert_eq!(jpeg(81), Err(Failed));
        assert_eq!(jpeg(82), Err(Failed));
        assert_eq!(jpeg(83), Err(Unavailable));
        assert_eq!(jpeg(84), Err(InvalidResponse));
        assert_eq!(jpeg(85), Err(InvalidResponse));
        assert_eq!(jpeg(86), Err(Failed));
        assert_eq!(jpeg(87), Err(Failed));
        assert_eq!(jpeg(88), Err(InvalidResponse));
        drop(image);
        drop(core);
        assert_eq!(
            fs::read_to_string(log).unwrap(),
            "png\njpeg\nrelease\nunload\n"
        );
    }

    #[test]
    fn image_copy_to_is_optional_independently_of_legacy_copy() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, _, core) = load_fixture(
            r#"
    EB_EXPORT uint32_t electrobunImageCreate(const uint8_t *b,uint32_t n,uint32_t w,uint32_t h,uint32_t s,uint32_t *id) {
        *id=1;return 0;
    }
    EB_EXPORT uint32_t electrobunImageCopyTo(uint32_t id,uint32_t format,uint32_t quality,void *ctx,
            uint32_t (*sink)(void *, const uint8_t *, uint32_t)){
        const uint8_t data[]={255,216,255,217};
        return sink(ctx,data,sizeof(data));
    }
    EB_EXPORT uint32_t electrobunImageRelease(uint32_t id){return 0;}
    "#,
        );
        let image = core
            .create_image_rgba(
                &[0; 4],
                ImageInfo {
                    width: 1,
                    height: 1,
                    scale: 1000,
                },
            )
            .unwrap();
        assert_eq!(
            image.copy(ImageFormat::Jpeg { quality: 75 }).unwrap(),
            [255, 216, 255, 217]
        );
    }

    #[test]
    fn native_image_mock_validates_transforms_copy_growth_and_ownership() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
    static const uint8_t rgba[]={1,2,3,4,5,6,7,8};
    static const uint8_t png[]={137,80,78,71,13,10,26,10,1,2};
    static const uint8_t jpeg[]={255,216,255,217};
    static int released[6],retained;
    EB_EXPORT uint32_t electrobunImageCreate(const uint8_t *bytes,uint32_t n,uint32_t w,uint32_t h,uint32_t s,uint32_t *out){
        if(n!=8 || w!=2 || h!=1 || s!=1500 || memcmp(bytes,rgba,n))return 5;
        *out=1;return 0;
    }
    EB_EXPORT uint32_t electrobunImageDecode(const uint8_t *bytes,uint32_t n,uint32_t edge,uint32_t s,uint32_t *out){
        if(n!=sizeof(png)||memcmp(bytes,png,n)||edge!=1||s!=1000)return 4;
        *out=2;return 0;
    }
    EB_EXPORT uint32_t electrobunImageInfo(uint32_t id,uint32_t *out){
        if(id==0||id>5||released[id])return 6;
        out[0]=id==1?2:1;out[1]=1;out[2]=id==2?1000:1500;return 0;
    }
    EB_EXPORT uint32_t electrobunImageTransform(uint32_t id,uint32_t op,uint32_t x,uint32_t y,uint32_t w,uint32_t h,uint32_t *out){
        if(id!=1||y)return 5;
        if(op==1&&!x&&w==3&&h==2)*out=3;
        else if(op==2&&x==1&&w==1&&h==1)*out=4;
        else if(op==3&&!x&&w==2000&&!h)*out=5;
        else return 5;
        return 0;
    }
    EB_EXPORT uint32_t electrobunImageCopy(uint32_t id,uint32_t format,uint32_t quality,uint8_t *dst,uint32_t cap,uint32_t *used){
        if(!id||id>5||released[id])return 6;
        if(id==3){*used=33554433;return 7;}
        if(id==4){*used=cap+1;return 0;}
        if(id==5){*used=cap+1;return 7;}
        if((!dst)!=(cap==0))return 5;
        const uint8_t *source=NULL;
        if(format==1&&!quality){source=rgba;*used=sizeof(rgba);}
        else if(format==2&&!quality){source=png;*used=cap?sizeof(png):8;}
        else if(format==3&&quality==88){source=jpeg;*used=sizeof(jpeg);}
        else return 5;
        if(cap<*used)return 7;
        memcpy(dst,source,*used);return 0;
    }
    EB_EXPORT uint32_t electrobunSetTrayNativeImage(uint32_t tray,uint32_t id){
        if(tray!=8||id!=1||released[id])return 6;
        retained=1;record("tray\n");return 0;
    }
    EB_EXPORT uint32_t electrobunWriteClipboardImage(uint32_t id){
        if(id!=2||released[id])return 6;
        record("clipboard\n");return 0;
    }
    EB_EXPORT uint32_t electrobunImageRelease(uint32_t id){
        if(id>5||!id||released[id]++){record("bad release\n");return 6;}
        record("release\n");
        return id==5?4:0;
    }
    EB_EXPORT int mockRetainedTray(void){return retained && released[1]==1;}
    "#,
        );
        use ImageFormat::*;
        let info = ImageInfo {
            width: 2,
            height: 1,
            scale: 1500,
        };
        let pixels = [1, 2, 3, 4, 5, 6, 7, 8];
        let image = core.create_image_rgba(&pixels, info).unwrap();
        assert_eq!(image.info(), Ok(info));
        let png = image.copy(Png).unwrap();
        assert_eq!(png.len(), 10);
        assert_eq!(
            image.copy(Jpeg { quality: 88 }).unwrap(),
            [255, 216, 255, 217]
        );
        assert_eq!(
            image.copy(Jpeg { quality: 0 }),
            Err(DesktopError::InvalidArgument)
        );
        let thumbnail = core.decode_image(&png, 1, 1000).unwrap();
        assert_eq!(thumbnail.info().unwrap().width, 1);
        thumbnail.write_clipboard().unwrap();
        let resized = image.resize(3, 2).unwrap();
        let crop = image.crop(1, 0, 1, 1).unwrap();
        let variant = image.scale_variant(2000).unwrap();
        assert_eq!(image.copy(Rgba).unwrap(), pixels);
        image.set_tray_image(8).unwrap();
        image.release().unwrap();
        let retained: unsafe extern "C" fn() -> i32 = core._lib.symbol("mockRetainedTray").unwrap();
        assert_eq!(unsafe { retained() }, 1);
        assert_eq!(resized.copy(Png), Err(DesktopError::InvalidResponse));
        assert_eq!(crop.copy(Png), Err(DesktopError::InvalidResponse));
        assert_eq!(variant.copy(Png), Err(DesktopError::WouldBlock));
        assert_eq!(variant.release(), Err(DesktopError::Failed));
        drop((resized, crop, thumbnail));
        drop(core);
        assert_eq!(
            fs::read_to_string(log).unwrap(),
            "clipboard\ntray\nrelease\nrelease\nrelease\nrelease\nrelease\nunload\n"
        );
    }

    #[test]
    fn image_limits_and_missing_release_reject_before_creation() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
    EB_EXPORT uint32_t electrobunImageCreate(const uint8_t *bytes,uint32_t len,uint32_t w,uint32_t h,uint32_t scale,uint32_t *out){
        record("unexpected create\n");return 4;
    }
    "#,
        );
        let info = ImageInfo {
            width: 1,
            height: 1,
            scale: 1000,
        };
        assert_eq!(image_rgba_len(4096, 4096), Some(64 << 20));
        assert_eq!(image_rgba_len(4097, 4096), None);
        assert_eq!(image_rgba_len(1, 8193), None);
        assert!(matches!(
            core.create_image_rgba(&[0; 4], ImageInfo { scale: 0, ..info }),
            Err(DesktopError::InvalidArgument)
        ));
        assert!(matches!(
            core.create_image_rgba(&[0; 3], info),
            Err(DesktopError::InvalidArgument)
        ));
        assert!(matches!(
            core.decode_image(&[], 0, 1000),
            Err(DesktopError::InvalidArgument)
        ));
        assert!(matches!(
            core.decode_image(&[0], 8193, 1000),
            Err(DesktopError::InvalidArgument)
        ));
        assert!(matches!(
            core.create_image_rgba(&[0; 4], info),
            Err(DesktopError::Unavailable)
        ));
        assert!(matches!(
            core.decode_image(&[0], 0, 1000),
            Err(DesktopError::Unavailable)
        ));
        drop(core);
        assert_eq!(fs::read_to_string(log).unwrap(), "unload\n");
    }

    #[test]
    fn clipboard_formats_use_one_transaction_and_explicit_reads() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
    #ifdef _WIN32
    #define ROOT "C:/"
    #else
    #define ROOT "/"
    #endif
    static const uint8_t png[] = {
        137,80,78,71,13,10,26,10,0,0,0,13,73,72,68,82,0,0,0,1,0,0,0,1,8,4,0,0,0,181,28,12,2,0,
        0,0,11,73,68,65,84,120,218,99,100,248,15,0,1,5,1,1,39,24,227,102,0,0,0,0,73,69,78,68,174,66,96,130
    };
    EB_EXPORT uint32_t electrobunWriteClipboard(const char *text, const char *html,
            const uint8_t *image, uint32_t n, const char *const *paths, uint32_t count) {
        record("publish\n");
        if (!text || *text || !html || strcmp(html,"<b></b>")) return 5;
        if (!image && !n && !paths && !count) return 0;
        if (!image || n!=sizeof(png) || memcmp(image,png,n) || !paths || count!=2 ||
            strcmp(paths[0],ROOT "one,two") || strcmp(paths[1],ROOT "\xe9\x9b\xaa")) return 5;
        return 1;
    }
    EB_EXPORT uint32_t electrobunReadClipboard(uint32_t format, uint8_t *dst, uint32_t cap, uint32_t *len) {
        const char files[]="[\"" ROOT "one,two\", \"" ROOT "\\u96ea\"]";
        switch (format) {
            case 1: record("text\n"); *len=0; return 0;
            case 2:
                if (cap<6000) { *len=6000; return 7; }
                record("html\n"); *len=7; memcpy(dst,"<b></b>",7); return 0;
            case 4: record("png\n"); *len=sizeof(png); memcpy(dst,png,*len); return 0;
            case 8: record("paths\n"); *len=sizeof(files)-1; memcpy(dst,files,*len); return 0;
            default: return 5;
        }
    }
    "#,
        );
        assert_eq!(
            core.read_clipboard(ClipboardFormat::Text),
            Ok(ClipboardData::Text(String::new()))
        );
        assert_eq!(
            core.read_clipboard(ClipboardFormat::Html),
            Ok(ClipboardData::Html("<b></b>".into()))
        );
        let ClipboardData::Png(png) = core.read_clipboard(ClipboardFormat::Png).unwrap() else {
            panic!()
        };
        let root = if cfg!(windows) { "C:/" } else { "/" };
        let files = [format!("{root}one,two"), format!("{root}雪")];
        assert_eq!(
            core.read_clipboard(ClipboardFormat::Files),
            Ok(ClipboardData::Files(
                files.iter().map(PathBuf::from).collect()
            ))
        );
        let fallback = ClipboardWrite {
            text: Some(""),
            html: Some("<b></b>"),
            ..Default::default()
        };
        core.write_clipboard(fallback).unwrap();
        assert_eq!(
            core.write_clipboard(ClipboardWrite {
                png: Some(&png),
                files: Some(&[&files[0], &files[1]]),
                ..fallback
            }),
            Err(DesktopError::Unavailable)
        );
        drop(core);
        assert_eq!(
            fs::read_to_string(log).unwrap(),
            "text\nhtml\npng\npaths\npublish\npublish\nunload\n"
        );
    }

    #[test]
    fn clipboard_snapshots_reject_bad_lengths_paths_and_corrupt_bytes() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, _, core) = load_fixture(
            r#"
    EB_EXPORT uint32_t electrobunReadClipboard(uint32_t format, uint8_t *dst, uint32_t cap, uint32_t *len) {
        static int changes;
        switch (format) {
            case 1:
                switch (changes++) {
                    case 0: *len=1; dst[0]=255; return 0;
                    case 1: *len=cap+1; return 0;
                    case 2: *len=4194305; return 7;
                    default: return 2;
                }
            case 2: *len=cap+1; return 7;
            case 4: *len=1; dst[0]=0; return 0;
            case 8: *len=2; memcpy(dst,"[]",2); return 0;
            default: return 5;
        }
    }
    "#,
        );
        use ClipboardFormat::*;
        for format in [Text, Text, Text, Png, Files] {
            assert_eq!(
                core.read_clipboard(format),
                Err(DesktopError::InvalidResponse)
            );
        }
        assert_eq!(core.read_clipboard(Text), Err(DesktopError::Denied));
        assert_eq!(core.read_clipboard(Html), Err(DesktopError::WouldBlock));
        for bad in [
            r#"["relative"]"#,
            r#"["file:///tmp/name"]"#,
            r#"["/a",]"#,
            r#"["/a\u0000x"]"#,
            r#"[123]"#,
        ] {
            assert!(clipboard_paths(bad).is_none());
        }
    }

    #[test]
    fn clipboard_write_requires_explicit_text_fallback_and_bounded_formats() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, _, core) = load_fixture("");
        let empty = ClipboardWrite::default();
        for item in [
            empty,
            ClipboardWrite {
                html: Some("<b>test</b>"),
                ..empty
            },
            ClipboardWrite {
                text: Some("a\0b"),
                ..empty
            },
            ClipboardWrite {
                text: Some(&"a".repeat(CLIPBOARD_TEXT_LIMIT + 1)),
                ..empty
            },
            ClipboardWrite {
                png: Some(&[]),
                ..empty
            },
            ClipboardWrite {
                files: Some(&[]),
                ..empty
            },
            ClipboardWrite {
                files: Some(&["relative"]),
                ..empty
            },
        ] {
            assert_eq!(
                core.write_clipboard(item),
                Err(DesktopError::InvalidArgument)
            );
        }
        assert_eq!(
            core.read_clipboard(ClipboardFormat::Text),
            Err(DesktopError::Unavailable)
        );
        assert_eq!(
            core.write_clipboard(ClipboardWrite {
                text: Some(""),
                ..empty
            }),
            Err(DesktopError::Unavailable)
        );
    }

    #[test]
    fn detailed_tray_clicks_coexist_with_actions_and_ignore_stale_callbacks() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
    static TrayHandler detail[8],late;
    static int menu;
    EB_EXPORT uint32_t electrobunSetTrayClickHandler(uint32_t id,TrayHandler handler){
        if(id>=8)return 6;
        if(handler && detail[id])return 8;
        if(handler)late=handler;
        detail[id]=handler;
        return 0;
    }
    EB_EXPORT void activateTray(uint32_t id) {
        if(detail[id])detail[id](id,"{\"button\":2,\"modifiers\":13}");
        if(handlers[id])handlers[id](id,"click");
    }
    EB_EXPORT void lateTray(uint32_t id){late(id,"{\"button\":3,\"modifiers\":2}");}
    EB_EXPORT uint32_t electrobunSetTrayTooltip(uint32_t id,const char* text){
        return !strcmp(text,"tip") || !*text ? 0:5;
    }
    EB_EXPORT uint32_t electrobunSetTrayMenuTrigger(uint32_t id,uint32_t mode){return mode==4?0:1;}
    EB_EXPORT uint32_t electrobunUpdateTrayMenu(uint32_t id,const char* json){
        if(strcmp(json,"[{\"label\":\"Test\"}]"))return 5;
        menu=1;return 0;
    }
    EB_EXPORT uint32_t electrobunPopupTrayMenu(uint32_t id,uint32_t mode,double x,double y){
        if(!menu)return 1;
        if(mode==2)return x==-124.25 && y==3.5 ? 0:5;
        return mode<2 && !x && !y?0:5;
    }
    "#,
        );
        static CLICK: Mutex<Option<TrayClick>> = Mutex::new(None);
        static ACTIONS: AtomicUsize = AtomicUsize::new(0);
        extern "C" fn click(_: u32, value: TrayClick) {
            if let Ok(mut slot) = CLICK.try_lock() {
                *slot = Some(value);
            }
        }
        extern "C" fn other(_: u32, _: TrayClick) {}
        extern "C" fn action(_: u32, _: *const c_char) {
            ACTIONS.fetch_add(1, Ordering::Relaxed);
        }
        let activate: unsafe extern "C" fn(u32) = core._lib.symbol("activateTray").unwrap();
        let late: unsafe extern "C" fn(u32) = core._lib.symbol("lateTray").unwrap();
        let options = || TrayOptions {
            title: "Demo",
            image: "",
            is_template: false,
            width: 18,
            height: 20,
        };
        let id = core.create_tray_with_handler(options(), action).unwrap();
        core.set_tray_tooltip(id, "tip").unwrap();
        core.set_tray_tooltip(id, "").unwrap();
        for invalid in ["bad\0text", &"é".repeat(2049)] {
            assert_eq!(
                core.set_tray_tooltip(id, invalid),
                Err(DesktopError::InvalidArgument)
            );
        }
        core.set_tray_menu_trigger(id, TrayMenuTrigger::Manual)
            .unwrap();
        assert_eq!(
            core.popup_tray_menu(id, TrayMenuPosition::Tray),
            Err(DesktopError::Unavailable)
        );
        core.update_tray_menu_json(id, r#"[{"label":"Test"}]"#)
            .unwrap();
        assert_eq!(
            core.update_tray_menu_json(id, "{}"),
            Err(DesktopError::InvalidArgument)
        );
        for pos in [
            TrayMenuPosition::Cursor,
            TrayMenuPosition::Tray,
            TrayMenuPosition::Logical { x: -124.25, y: 3.5 },
        ] {
            core.popup_tray_menu(id, pos).unwrap();
        }
        core.set_tray_click_handler(id, Some(click)).unwrap();
        assert_eq!(
            core.set_tray_click_handler(id, Some(other)),
            Err(DesktopError::WouldBlock)
        );
        unsafe { activate(id) };
        assert_eq!(
            CLICK.lock().unwrap().take(),
            Some(TrayClick {
                button: TrayButton::Right,
                shift: true,
                control: false,
                alt: true,
                meta: true
            })
        );
        core.set_tray_click_handler(id, None).unwrap();
        unsafe { activate(id) };
        assert_eq!(CLICK.lock().unwrap().take(), None);
        assert_eq!(ACTIONS.load(Ordering::Relaxed), 2);
        let plain = core.create_tray(options()).unwrap();
        core.set_tray_click_handler(plain, Some(click)).unwrap();
        unsafe { activate(plain) };
        assert!(CLICK.lock().unwrap().take().is_some());
        core.remove_tray(plain).unwrap();
        unsafe { late(plain) };
        assert!(CLICK.lock().unwrap().is_none());
        assert_eq!(
            core.set_tray_click_handler(plain, Some(click)),
            Err(DesktopError::InvalidHandle)
        );
        drop(core);
        assert_eq!(ACTIONS.load(Ordering::Relaxed), 2);
        assert_eq!(
            fs::read_to_string(log).unwrap(),
            "interactive\nplain\nremove\nremove\nunload\n"
        );
    }

    #[test]
    fn tray_geometry_uses_fresh_top_left_bounds_and_partial_older_core_support() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, _, core) = load_fixture(
            r#"
    EB_EXPORT uint32_t electrobunGetTrayBounds(uint32_t id,double *rect){
        rect[0]=-800.5;rect[1]=-33;rect[2]=19;rect[3]=id==4?0:20;
        return id==5?1:0;
    }
    EB_EXPORT uint32_t electrobunGetTrayPopupBounds(uint32_t id,double w,double h,double gap,double *rect){
        if(id!=3)return 6;
        rect[0]=-850;rect[1]=-13+gap;rect[2]=w;rect[3]=h;
        return 0;
    }
    "#,
        );
        assert_eq!(
            rect_values(core.get_visible_tray_bounds(3).unwrap()),
            [-800.5, -33., 19., 20.]
        );
        assert!(matches!(
            core.get_visible_tray_bounds(4),
            Err(DesktopError::InvalidResponse)
        ));
        assert!(matches!(
            core.get_visible_tray_bounds(5),
            Err(DesktopError::Unavailable)
        ));
        assert_eq!(
            rect_values(core.get_tray_popup_bounds(3, 200., 130., 2.).unwrap()),
            [-850., -11., 200., 130.]
        );
        assert!(matches!(
            core.get_tray_popup_bounds(3, 200., 130., -1.),
            Err(DesktopError::InvalidArgument)
        ));
        assert_eq!(
            core.set_tray_tooltip(3, "test"),
            Err(DesktopError::Unavailable)
        );
        assert_eq!(
            core.set_tray_click_handler(3, None),
            Err(DesktopError::Unavailable)
        );
    }

    #[test]
    fn desktop_bindings_round_trip_and_unregister_before_unload() {
        let _lock = TEST_LOCK.lock().unwrap();
        static CLICK: Mutex<Option<(u32, String)>> = Mutex::new(None);
        extern "C" fn on_click(id: u32, json: *const c_char) {
            let copy = unsafe { CStr::from_ptr(json) }
                .to_string_lossy()
                .into_owned();
            *CLICK.lock().unwrap() = Some((id, copy));
        }

        let (_dir, log, core) = load_fixture(
            r#"
EB_EXPORT void getWindowContentSize(uint32_t id, double *w, double *h) {
    if (id == 3) { *w = 512.5; *h = 320; }
}
EB_EXPORT uint32_t electrobunListWindowIds(uint32_t *ids, uint32_t capacity, uint32_t *count) {
    if (!ids) return 5;
    if (capacity < 9) { *count = 9; return 7; }
    if (capacity == 9) { *count = 12; return 7; }
    *count = 2; ids[0] = 3; ids[1] = 9; return 0;
}
EB_EXPORT void webviewFocus(uint32_t id) { if (id == 8) record("focus\n"); }
EB_EXPORT void setTrayImage(uint32_t id, const char *image) {
    if (id == 4 && !strcmp(image, "new icon.png")) record("image\n");
}
EB_EXPORT void setTrayMenu(uint32_t id, const char *menu) {
    if (id < 8 && handlers[id]) {
        record("menu\n");
        handlers[id](id, !strcmp(menu, "[]") ? "empty" : "open");
    }
}
static uint8_t png[8] = {137,80,78,71,13,10,26,10};
static int reads;
EB_EXPORT size_t clipboardCopyPNG(uint8_t *dest, size_t capacity) {
    if (!dest) return (reads == 2) ? (16u << 20) + 1 : 10;
    if (capacity != 10 || ++reads != 1) return 0;
    memcpy(dest, png, sizeof png);
    return sizeof png;
}
EB_EXPORT void clipboardWriteImage(const uint8_t *bytes, uint64_t length) {
    if (length == sizeof png && !memcmp(bytes, png, length)) record("png\n");
}
static void (*notify)(uint32_t, const char *);
EB_EXPORT int32_t notificationCapabilities(void) { return 1; }
EB_EXPORT bool setNotificationHandler(void (*handler)(uint32_t, const char *)) {
    notify = handler;
    record(handler ? "register\n" : "unregister\n");
    return true;
}
EB_EXPORT bool showNotificationWithOptions(const char *json) {
    if (!notify) return false;
    notify(0, json);
    return true;
}
"#,
        );
        assert_eq!(core.list_window_ids().unwrap(), [3, 9]);
        let frame = core.get_window_content_bounds(3).unwrap();
        assert_eq!(
            (frame.x, frame.y, frame.width, frame.height),
            (0.0, 0.0, 512.5, 320.0)
        );
        assert!(core.get_window_content_bounds(99).is_err());
        core.focus_webview(8).unwrap();
        static ACTIONS: Mutex<Vec<(u32, String)>> = Mutex::new(Vec::new());
        extern "C" fn on_action(id: u32, action: *const c_char) {
            let copy = unsafe { CStr::from_ptr(action) }
                .to_string_lossy()
                .into_owned();
            ACTIONS.lock().unwrap().push((id, copy));
        }
        let options = || TrayOptions {
            title: "Demo",
            image: "",
            is_template: true,
            width: 18,
            height: 20,
        };
        let plain = core.create_tray(options()).unwrap();
        assert!(core.set_tray_menu_json(plain, "[]").is_err());
        core.remove_tray(plain).unwrap();
        let first = core.create_tray_with_handler(options(), on_action).unwrap();
        let second = core.create_tray_with_handler(options(), on_action).unwrap();
        assert!(core.set_tray_image(first, "bad\0image").is_err());
        core.set_tray_image(first, "new icon.png").unwrap();
        core.set_tray_menu_json(first, r#"[{"label":"Open","action":"open"}]"#)
            .unwrap();
        core.set_tray_menu_json(first, "[]").unwrap();
        core.remove_tray(first).unwrap();
        assert!(core.set_tray_menu_json(first, "[]").is_err());
        core.set_tray_menu_json(second, "[]").unwrap();

        let png = core.clipboard_read_png().unwrap().unwrap();
        assert_eq!(png, PNG_SIGNATURE);
        assert!(core.clipboard_read_png().unwrap().is_none());
        assert!(core.clipboard_read_png().is_err());
        assert!(core.clipboard_write_png(b"invalid").is_err());
        core.clipboard_write_png(&png).unwrap();

        let caps = core.notification_capabilities();
        assert!(caps.click_events);
        assert!(!caps.foreground_presentation);
        let options = r#"{"id":"a","title":"Snow 雪","data":{"key":1}}"#;
        assert!(!core.show_notification_with_options_json(options).unwrap());
        core.set_notification_handler(Some(on_click)).unwrap();
        assert!(core
            .show_notification_with_options_json(&"x".repeat(65537))
            .is_err());
        assert!(core.show_notification_with_options_json(options).unwrap());
        assert_eq!(CLICK.lock().unwrap().take(), Some((0, options.to_string())));
        core.set_notification_handler(None).unwrap();
        assert!(!core.show_notification_with_options_json(options).unwrap());
        core.set_notification_handler(Some(on_click)).unwrap();
        drop(core);
        assert_eq!(
            fs::read_to_string(log).unwrap(),
            concat!(
                "focus\nplain\nremove\ninteractive\ninteractive\nimage\nmenu\nmenu\nremove\nmenu\n",
                "png\nregister\nunregister\nregister\nremove\nunregister\nunload\n"
            )
        );
        // The fixture invokes a retained handler inside removeTray. Neither
        // explicit removal nor drop should let that late click reach the app.
        assert_eq!(
            *ACTIONS.lock().unwrap(),
            [
                (first, "open".into()),
                (first, "empty".into()),
                (second, "empty".into())
            ]
        );
    }

    #[test]
    fn notification_registration_rejects_overlapping_changes_and_detaches_on_drop() {
        use std::sync::{Arc, Weak};
        let _lock = TEST_LOCK.lock().unwrap();
        static APP: Mutex<Weak<Core>> = Mutex::new(Weak::new());
        static RESULTS: Mutex<Vec<Result<(), String>>> = Mutex::new(Vec::new());

        extern "C" fn during_install(_: u32, _: *const c_char) {
            let app = APP.lock().unwrap().upgrade().unwrap();
            let reentrant = app.set_notification_handler(None);
            let concurrent = std::thread::spawn(move || app.set_notification_handler(None))
                .join()
                .unwrap();
            RESULTS.lock().unwrap().extend([reentrant, concurrent]);
        }

        let (_dir, log, core) = load_fixture(
            r#"
static bool registered;
EB_EXPORT bool setNotificationHandler(void (*handler)(uint32_t, const char *)) {
    if (handler && registered) return false;
    registered = handler != NULL;
    record(handler ? "register\n" : "unregister\n");
    if (handler) handler(0, "{}");
    return true;
}
"#,
        );
        let app = Arc::new(core);
        *APP.lock().unwrap() = Arc::downgrade(&app);
        app.set_notification_handler(Some(during_install)).unwrap();
        let results = RESULTS.lock().unwrap();
        assert_eq!(results.len(), 2);
        for result in results.iter() {
            assert_eq!(
                result.as_ref().unwrap_err(),
                "notification handler registration busy"
            );
        }
        drop(results);
        // A rejected replacement must not erase the original registration.
        assert!(app.set_notification_handler(Some(during_install)).is_err());
        drop(app);
        assert_eq!(
            fs::read_to_string(log).unwrap(),
            "register\nunregister\nunload\n"
        );
    }

    fn launch_app() -> AppInfo {
        AppInfo {
            identifier: "dev.example".into(),
            name: "Ignored".into(),
            channel: "stable".into(),
        }
    }

    #[test]
    fn launch_forwarding_preserves_the_app_tail_and_never_releases_a_secondary() {
        let _lock = TEST_LOCK.lock().unwrap();
        let app = launch_app();
        assert_eq!(
            instance_request(
                &app,
                Some("p 雪"),
                &["--", "", "a b", "\"\\\n"],
                Some("/tmp/案")
            )
            .unwrap(),
            r#"{"identifier":"dev.example","channel":"stable","profile":"p 雪","argv":["--","","a b","\"\\\n"],"cwd":"/tmp/案"}"#
        );
        assert_eq!(
            instance_request(&app, None, &["\0"], None),
            Err(LaunchError::InvalidArgument)
        );
        assert_eq!(
            instance_request(&app, None, &[""; 4097], None),
            Err(LaunchError::InvalidArgument)
        );
        assert_eq!(
            instance_request(&app, None, &[&"\u{1}".repeat(256 * 1024)], None),
            Err(LaunchError::InvalidArgument)
        );
        let (_dir, log, core) = load_fixture(
            r#"
EB_EXPORT uint32_t electrobunClaimInstance(const uint8_t *req, uint32_t len, uint32_t *primary) {
    const char expected[] = "{\"identifier\":\"dev.example\",\"channel\":\"stable\",\"argv\":[\"--\",\"a b\"]}";
    if (len != sizeof(expected) - 1 || memcmp(req, expected, len)) {
        *primary = 1; return 2; // garbage output must be ignored on failure
    }
    *primary = 0; return 0;
}
EB_EXPORT uint32_t electrobunReleaseInstance(void) { record("unexpected release\n"); return 0; }
"#,
        );
        assert_eq!(
            core.claim_instance(&app, None, &[], None),
            Err(LaunchError::Denied)
        );
        assert_eq!(
            core.claim_instance(&app, None, &["--", "a b"], None),
            Ok(InstanceRole::Forwarded)
        );
        drop(core);
        assert_eq!(fs::read_to_string(log).unwrap(), "unload\n");
    }

    #[test]
    fn file_drop_wakes_inline_drains_one_item_per_read_and_detaches() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
    #ifdef _WIN32
    #define ROOT "C:/"
    #else
    #define ROOT "/"
    #endif
    static uint32_t mask, index_;
    EB_EXPORT uint32_t electrobunSetFileDrop(uint32_t id, uint32_t actions, void (*wake)(uint32_t)) {
        if (id != 42) return 6;
        if (mask && actions == 1) return 8;
        if (!actions) record("detach\n");
        mask = actions;
        index_ = 0;
        if (wake) wake(id);
        return 0;
    }
    EB_EXPORT uint32_t electrobunReadFileDrop(uint32_t id, uint8_t *dst, uint32_t cap, uint32_t *len,
                                             double *x, double *y, uint32_t *action) {
        if (id != 42 || !mask) return 6;
        if (index_ == 2) return 8;
        if (!x || !y || !action) return 5;
        const char *path = index_ ? ROOT "b" : ROOT "a,\xe9\x9b\xaa";
        *len = (uint32_t)strlen(path);
        if (!dst && !cap) return 7;
        if (cap != *len || !dst) return 5;
        memcpy(dst, path, *len);
        *x = 7.25; *y = 0.5;
        *action = mask == 3 ? ++index_ : 3;
        return 0;
    }
    "#,
        );
        static VIEW: AtomicUsize = AtomicUsize::new(0);
        extern "C" fn wake(view: u32) {
            VIEW.store(view as usize, Ordering::Release);
        }
        assert_eq!(
            core.set_file_drop(42, None, Some(wake)),
            Err(DesktopError::InvalidArgument)
        );
        core.set_file_drop(42, Some(FileActions::CopyOrLink), Some(wake))
            .unwrap();
        assert_eq!(VIEW.load(Ordering::Acquire), 42);
        let root = if cfg!(windows) { "C:/" } else { "/" };
        for (file, action) in [("a,雪", FileAction::Copy), ("b", FileAction::Link)] {
            assert_eq!(
                core.read_file_drop(42).unwrap(),
                FileDrop {
                    path: PathBuf::from(root).join(file),
                    x: 7.25,
                    y: 0.5,
                    action,
                }
            );
        }
        assert_eq!(core.read_file_drop(42), Err(DesktopError::WouldBlock));
        core.set_file_drop(42, Some(FileActions::Link), None)
            .unwrap();
        assert_eq!(core.read_file_drop(42), Err(DesktopError::InvalidResponse));
        core.set_file_drop(42, None, None).unwrap();
        assert_eq!(core.read_file_drop(42), Err(DesktopError::InvalidHandle));
        core.set_file_drop(42, Some(FileActions::Link), Some(wake))
            .unwrap();
        assert_eq!(
            core.set_file_drop(42, Some(FileActions::Copy), None),
            Err(DesktopError::WouldBlock)
        );
        drop(core);
        assert_eq!(fs::read_to_string(log).unwrap(), "detach\ndetach\nunload\n");
    }

    #[test]
    fn drag_files_forwards_gesture_errors_and_releases_each_observation_once() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
    #ifdef _WIN32
    #define ROOT "C:/"
    #else
    #define ROOT "/"
    #endif
    EB_EXPORT uint32_t electrobunDragFiles(uint32_t id, const char *const *paths, uint32_t n,
                                          uint32_t actions, void (*wake)(uint64_t), uint64_t *token) {
        if (n != 2 || strcmp(paths[0], ROOT "a b") || strcmp(paths[1], ROOT "x,y") || actions != 1) return 5;
        if (id == 1) return 2;
        *token = ((uint64_t)1 << 48) + id;
        if (wake) wake(*token);
        return 0;
    }
    EB_EXPORT uint32_t electrobunReadDragFiles(uint32_t id, uint64_t token, uint32_t *action) {
        if (token != ((uint64_t)1 << 48) + id) return 6;
        if (id == 2) return 8;
        if (id == 3) return 3;
        *action = id == 4 ? 2 : 1;
        return 0;
    }
    EB_EXPORT uint32_t electrobunReleaseDragFiles(uint32_t id, uint64_t token) {
        if (token != ((uint64_t)1 << 48) + id) return 6;
        record("release\n");
        return 0;
    }
    "#,
        );
        static WAKE: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        extern "C" fn wake(token: u64) {
            WAKE.store(token, Ordering::Release);
        }
        let paths = if cfg!(windows) {
            ["C:/a b", "C:/x,y"]
        } else {
            ["/a b", "/x,y"]
        };
        let start = |id| core.drag_files(id, &paths, FileActions::Copy, Some(wake));
        assert!(matches!(start(1), Err(DesktopError::Denied)));
        assert_eq!(WAKE.load(Ordering::Acquire), 0);
        assert_eq!(start(2).unwrap().read(), Err(DesktopError::WouldBlock));
        assert_eq!(start(3).unwrap().read(), Err(DesktopError::Cancelled));
        assert_eq!(start(4).unwrap().read(), Err(DesktopError::InvalidResponse));
        let drag = start(5).unwrap();
        assert_eq!(drag.token(), (1 << 48) + 5);
        assert_eq!(WAKE.load(Ordering::Acquire), drag.token());
        assert_eq!(drag.read(), Ok(FileAction::Copy));
        assert_eq!(drag.read(), Ok(FileAction::Copy));
        drag.release().unwrap();
        drop(core);
        assert_eq!(
            fs::read_to_string(log).unwrap(),
            "release\nrelease\nrelease\nrelease\nunload\n"
        );
    }

    #[test]
    fn file_transfer_requires_all_symbols_and_valid_paths_before_start() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
    EB_EXPORT uint32_t electrobunDragFiles(uint32_t id, const char *const *paths, uint32_t n,
                                          uint32_t actions, void (*wake)(uint64_t), uint64_t *token) {
        record("started\n");
        return 4;
    }
    EB_EXPORT uint32_t electrobunSetFileDrop(uint32_t id, uint32_t actions, void (*wake)(uint32_t)) {
        record("attached\n");
        return 4;
    }
    "#,
        );
        let root = if cfg!(windows) { "C:/" } else { "/" };
        let path = format!("{root}{}", "a".repeat(131072 - root.len()));
        let drag = |paths: &[&str]| core.drag_files(42, paths, FileActions::Link, None);
        assert!(matches!(
            drag(&[path.as_str(); 8]),
            Err(DesktopError::Unavailable)
        ));
        for invalid in [
            &[][..],
            &["relative"],
            &[&format!("{root}\0")],
            &[&format!("{path}a")],
            &[root; 65],
            &[path.as_str(); 9],
        ] {
            assert!(matches!(drag(invalid), Err(DesktopError::InvalidArgument)));
        }
        assert_eq!(
            core.set_file_drop(42, Some(FileActions::Copy), None),
            Err(DesktopError::Unavailable)
        );
        drop(core);
        assert_eq!(fs::read_to_string(log).unwrap(), "unload\n");
    }

    #[test]
    fn download_mock_defers_until_explicit_accept_and_preserves_control_status() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
    #ifdef _WIN32
    #define ROOT "C:/"
    #else
    #define ROOT "/"
    #endif
    static void (*notify_download)(uint32_t);
    static int pending,stage;
    EB_EXPORT uint32_t electrobunConfigureWebviewDownloads(uint32_t view,void (*wake)(uint32_t)) {
        if (view!=70 || !wake) return 6;
        if (notify_download) return 2;
        pending=1;
        notify_download=wake;
        wake(view);
        return 0;
    }
    EB_EXPORT uint32_t electrobunReadWebviewDownload(uint32_t view,uint8_t *dst,uint32_t cap,uint32_t *len) {
        if (view!=70) return 6;
        if (!pending) return 8;
        const char *phases[]={"requested","started","paused","progress","cancelled"};
        const char *path=stage==0?"":ROOT "approved";
        const char *format="{\"webviewId\":70,\"downloadId\":4294967295,\"phase\":\"%s\",\"canPause\":%s,"
          "\"canResume\":%s,\"receivedBytes\":%s,\"totalBytes\":-1,\"url\":\"https://example.invalid\","
          "\"filename\":\"../untrusted\",\"destinationPath\":\"%s\",\"errorMessage\":\"\"}";
        *len=stage?1024:70000;
        if (cap<*len) return 7;
        memset(dst,' ',*len);
        int n=snprintf((char*)dst,cap,format,phases[stage],stage==1?"true":"false",
                       stage==2?"true":"false",stage==3?"9007199254740993":"0",path);
        if (n<0 || (uint32_t)n>=*len) return 4;
        dst[n]=' ';pending=0;return 0;
    }
    EB_EXPORT uint32_t electrobunControlWebviewDownload(uint32_t view,uint32_t id,uint32_t action,const char *path) {
        if (view!=70 || id!=UINT32_MAX) return 6;
        if (stage==4) return 9;
        if (action==1 && (!path || strcmp(path,ROOT "approved"))) return 2;
        if (action!=1 && path) return 5;
        const uint32_t actions[]={1,3,4,2};
        if (action!=actions[stage]) return 1;
        stage++;pending=1;
        notify_download(view);
        return 0;
    }
    "#,
        );
        use WebviewDownloadAction::*;
        use WebviewDownloadPhase::*;
        static WAKES: AtomicUsize = AtomicUsize::new(0);
        extern "C" fn wake(id: u32) {
            if id == 70 {
                WAKES.fetch_add(1, Ordering::Relaxed);
            }
        }
        let mut downloads = core.configure_webview_downloads(70, wake).unwrap();
        assert!(matches!(
            core.configure_webview_downloads(70, wake),
            Err(DesktopError::Denied)
        ));
        let request = downloads.read().unwrap();
        assert_eq!(request.phase, Requested);
        assert_eq!(request.filename, "../untrusted");
        assert_eq!(request.total_bytes, None);
        assert_eq!(request.destination_path, None);
        assert_eq!(request.download_id, u32::MAX);
        let id = request.download_id;
        assert_eq!(downloads.read(), Err(DesktopError::WouldBlock));
        assert_eq!(downloads.control(id, Pause), Err(DesktopError::Unavailable));
        assert_eq!(
            downloads.control(id, Accept(&request.filename)),
            Err(DesktopError::InvalidArgument)
        );
        let root = if cfg!(windows) { "C:/" } else { "/" };
        assert_eq!(
            downloads.control(id, Accept(&format!("{root}exists"))),
            Err(DesktopError::Denied)
        );
        let approved = format!("{root}approved");
        downloads.control(id, Accept(&approved)).unwrap();
        let start = downloads.read().unwrap();
        assert_eq!(start.destination_path, Some(PathBuf::from(approved)));
        assert_eq!(start.phase, Started);
        assert!(start.can_pause);
        downloads.control(id, Pause).unwrap();
        let paused = downloads.read().unwrap();
        assert_eq!(paused.phase, Paused);
        assert!(paused.can_resume);
        downloads.control(id, Resume).unwrap();
        let progress = downloads.read().unwrap();
        assert_eq!(progress.phase, Progress);
        assert_eq!(progress.received_bytes, 9007199254740993);
        downloads.control(id, Cancel).unwrap();
        assert_eq!(downloads.read().unwrap().phase, Cancelled);
        assert_eq!(downloads.control(id, Cancel), Err(DesktopError::Closed));
        assert_eq!(WAKES.load(Ordering::Relaxed), 5);
        core.remove_webview(70).unwrap();
        drop(core);
        assert_eq!(fs::read_to_string(log).unwrap(), "remove-view\nunload\n");
    }

    #[test]
    fn download_record_checks_view_id_size_and_actual_destination() {
        let path = if cfg!(windows) { "C:/final" } else { "/final" };
        let record=r#"{"webviewId":1,"downloadId":2,"phase":"completed","canPause":false,"canResume":false,"receivedBytes":4,"totalBytes":4,"url":"","filename":"","destinationPath":"DEST","errorMessage":""}"#.replace("DEST",path);
        let decode = |json: &str| WebviewDownloadEvent::decode(1, json.as_bytes());
        let completed = decode(&record).unwrap();
        assert_eq!(completed.phase, WebviewDownloadPhase::Completed);
        assert_eq!(completed.destination_path, Some(PathBuf::from(path)));
        assert_eq!(completed.total_bytes, Some(4));
        let failed = record.replace("completed", "failed").replace(path, "");
        assert_eq!(decode(&failed).unwrap().phase, WebviewDownloadPhase::Failed);
        for bad in [
            record.replace(path, ""),
            record.replace(path, "relative"),
            record.replace("completed", "requested"),
            record.replace("completed", "other"),
            record.replace("Id\":1", "Id\":2"),
            record.replace("Id\":2", "Id\":0"),
            record.replace("false", "0"),
            record.replace("Bytes\":4", "Bytes\":-2"),
        ] {
            assert_eq!(decode(&bad), Err(DesktopError::InvalidResponse));
        }
    }

    #[test]
    fn download_opt_in_verifies_all_operations_before_install() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
    EB_EXPORT uint32_t electrobunConfigureWebviewDownloads(uint32_t id,void (*wake)(uint32_t)) {
        record("unexpected install\n");return 4;
    }
    "#,
        );
        extern "C" fn wake(_: u32) {}
        assert!(matches!(
            core.configure_webview_downloads(3, wake),
            Err(DesktopError::Unavailable)
        ));
        drop(core);
        assert_eq!(fs::read_to_string(log).unwrap(), "unload\n");
    }

    const LETTER: PageSettings = PageSettings {
        width: 612.,
        height: 792.,
        margin_top: 36.,
        margin_right: 36.,
        margin_bottom: 36.,
        margin_left: 36.,
    };

    const GUARDED_OUTPUT: &str = r#"
    static uint64_t document=UINT64_C(9007199254740993);
    EB_EXPORT void reloadSameURL(void) { ++document; }
    EB_EXPORT uint32_t electrobunGetWebviewOutputDocument(uint32_t id,uint64_t *out) {
        if(id==1) return 8;
        if(id==2) return 0;
        if(id!=4) return 6;
        *out=document;
        return 0;
    }
    EB_EXPORT uint32_t electrobunStartWebviewOutputForDocument(uint32_t id,uint64_t expected,
            uint32_t kind,const char *path,const char *settings,void (*wake)(uint64_t),uint64_t *token) {
        if(id!=4) return 6;
        if(expected!=document) return 3;
        if(!path || !wake) return 5;
        if(kind==2 && strstr(path,"doc.pdf") && settings) record("pdf\n");
        else if(kind==4 && strstr(path,"doc.png") && !settings) record("png\n");
        else return 5;
        *token=document+kind;
        wake(*token);
        return 0;
    }
    "#;

    #[test]
    fn webview_output_keeps_document_identity_across_a_prompt() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            &[
                GUARDED_OUTPUT,
                r#"
    EB_EXPORT uint32_t electrobunReadWebviewOutput(uint32_t id,uint64_t t) {
        return id==4 && (t==document+2 || t==document+4) ? 0 : 6;
    }
    EB_EXPORT uint32_t electrobunCancelWebviewOutput(uint32_t id,uint64_t t) {
        record("cancel\n"); return 0;
    }
    EB_EXPORT uint32_t electrobunReleaseWebviewOutput(uint32_t id,uint64_t t) {
        record("release\n"); return electrobunReadWebviewOutput(id,t);
    }
    "#,
            ]
            .concat(),
        );
        static WAKE: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        extern "C" fn wake(token: u64) {
            WAKE.store(token, Ordering::Release);
        }
        let root = if cfg!(windows) { "C:/" } else { "/" };
        let pdf = format!("{root}doc.pdf");
        let png = format!("{root}doc.png");
        use WebviewOutput::*;
        assert_eq!(
            core.webview_output_document(1),
            Err(DesktopError::WouldBlock)
        );
        assert_eq!(
            core.webview_output_document(2),
            Err(DesktopError::InvalidResponse)
        );
        assert_eq!(
            core.webview_output_document(3),
            Err(DesktopError::InvalidHandle)
        );
        assert_eq!(
            core.webview_output_document(0),
            Err(DesktopError::InvalidHandle)
        );
        assert!(matches!(
            core.start_webview_output_for_document(0, 1, PngSnapshot { path: &png }, Some(wake)),
            Err(DesktopError::InvalidHandle)
        ));
        let original = core.webview_output_document(4).unwrap();
        assert_eq!(original, (1 << 53) + 1);
        let reload: unsafe extern "C" fn() = core.desktop_symbol("reloadSameURL").unwrap();
        unsafe { reload() };
        for (document, error) in [
            (0, DesktopError::InvalidArgument),
            (original, DesktopError::Cancelled),
        ] {
            assert!(matches!(
                core.start_webview_output_for_document(4, document, PngSnapshot { path: &png }, Some(wake)),
                Err(e) if e == error
            ));
        }
        assert_eq!(WAKE.load(Ordering::Acquire), 0);
        let current = core.webview_output_document(4).unwrap();
        assert_eq!(current, original + 1);
        for output in [
            Pdf {
                path: &pdf,
                settings: Some(LETTER),
            },
            PngSnapshot { path: &png },
        ] {
            let mut request = core
                .start_webview_output_for_document(4, current, output, Some(wake))
                .unwrap();
            assert_eq!(request.token(), WAKE.swap(0, Ordering::AcqRel));
            request.read().unwrap();
            request.release().unwrap();
        }
        drop(core);
        assert_eq!(
            fs::read_to_string(log).unwrap(),
            "pdf\nrelease\npng\nrelease\nunload\n"
        );
    }

    #[test]
    fn webview_output_document_requires_complete_lifecycle() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, _, core) = load_fixture(GUARDED_OUTPUT);
        assert_eq!(
            core.webview_output_document(4),
            Err(DesktopError::Unavailable)
        );
        assert!(matches!(
            core.start_webview_output_for_document(
                4,
                1,
                WebviewOutput::PrintDialog { settings: None },
                None
            ),
            Err(DesktopError::Unavailable)
        ));
    }

    #[test]
    fn webview_output_mock_checks_capabilities_settings_inline_wake_and_release() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
    #ifdef _WIN32
    #define ROOT "C:/"
    #else
    #define ROOT "/"
    #endif
    static uint32_t result;
    static uint64_t current;
    EB_EXPORT uint32_t electrobunWebviewOutputCapabilities(uint32_t id,uint32_t *flags) {
        *flags=1|2|4|16|32;
        return id==4?0:6;
    }
    EB_EXPORT uint32_t electrobunStartWebviewOutput(uint32_t id,uint32_t kind,const char *path,
                                                     const char *options,void (*wake)(uint64_t),uint64_t *token) {
        if (current) return 8;
        if (id!=4) return 6;
        if (kind==1) {
            if (path) return 5;
            if (options) return 1;
        } else if (kind==2) {
            if (!path || strcmp(path,ROOT "doc.PDF") || !options ||
                strcmp(options,"{\"width\":612.0,\"height\":792.0,\"marginTop\":36.0,\"marginRight\":36.0,\"marginBottom\":36.0,\"marginLeft\":36.0}")) return 5;
        } else if (kind==4) {
            if (!path || options) return 5;
            if (!strcmp(path,ROOT "exists.png")) return 2;
        } else return 5;
        *token=current=UINT64_C(8589934592)+kind;
        result=kind==2?0:8;
        if (!result && wake) wake(*token);
        return 0;
    }
    EB_EXPORT uint32_t electrobunReadWebviewOutput(uint32_t id,uint64_t t) {
        return id==4 && current==t ? result : 6;
    }
    EB_EXPORT uint32_t electrobunCancelWebviewOutput(uint32_t id,uint64_t t) {
        if (id!=4 || current!=t) return 6;
        if (result==8) {result=3;record("cancel\n");}
        return 0;
    }
    EB_EXPORT uint32_t electrobunReleaseWebviewOutput(uint32_t id,uint64_t t) {
        if (id!=4 || current!=t) return 6;
        if (result==8) return 8;
        current=0;record("release\n");return 0;
    }
    "#,
        );
        use WebviewOutput::*;
        let root = if cfg!(windows) { "C:/" } else { "/" };
        assert_eq!(
            core.webview_output_capabilities(4).unwrap(),
            WebviewOutputCapabilities {
                print_dialog: true,
                pdf: true,
                png_snapshot: true,
                print_page_settings: false,
                pdf_page_settings: true,
                print_dialog_launch_only: true,
            }
        );
        assert_eq!(
            core.webview_output_capabilities(5),
            Err(DesktopError::InvalidHandle)
        );
        static WAKE: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        extern "C" fn wake(token: u64) {
            WAKE.store(token, Ordering::Release);
        }
        // Older Core supports immediate output. A guarded request must fail closed.
        assert_eq!(
            core.webview_output_document(4),
            Err(DesktopError::Unavailable)
        );
        assert!(matches!(
            core.start_webview_output_for_document(
                4,
                1,
                PngSnapshot {
                    path: &format!("{root}doc.png")
                },
                None,
            ),
            Err(DesktopError::Unavailable)
        ));
        let mut pdf = core
            .start_webview_output(
                4,
                Pdf {
                    path: &format!("{root}doc.PDF"),
                    settings: Some(LETTER),
                },
                Some(wake),
            )
            .unwrap();
        assert_eq!(WAKE.load(Ordering::Acquire), pdf.token());
        assert_eq!(pdf.read(), Ok(()));
        assert!(matches!(
            core.start_webview_output(4, PrintDialog { settings: None }, None),
            Err(DesktopError::WouldBlock)
        ));
        pdf.cancel().unwrap();
        assert_eq!(pdf.read(), Ok(()));
        pdf.release().unwrap();
        assert_eq!(pdf.read(), Err(DesktopError::InvalidHandle));
        drop(pdf);
        assert!(matches!(
            core.start_webview_output(
                4,
                PrintDialog {
                    settings: Some(LETTER)
                },
                None
            ),
            Err(DesktopError::Unavailable)
        ));
        assert!(matches!(
            core.start_webview_output(
                4,
                PngSnapshot {
                    path: &format!("{root}exists.png")
                },
                None
            ),
            Err(DesktopError::Denied)
        ));
        let mut png = core
            .start_webview_output(
                4,
                PngSnapshot {
                    path: &format!("{root}snapshot.png"),
                },
                None,
            )
            .unwrap();
        assert_eq!(png.read(), Err(DesktopError::WouldBlock));
        assert_eq!(png.release(), Err(DesktopError::WouldBlock));
        png.cancel().unwrap();
        assert_eq!(png.read(), Err(DesktopError::Cancelled));
        drop(png);
        drop(
            core.start_webview_output(4, PrintDialog { settings: None }, None)
                .unwrap(),
        );
        drop(core);
        assert_eq!(
            fs::read_to_string(log).unwrap(),
            "release\ncancel\nrelease\ncancel\nrelease\nunload\n"
        );
    }

    #[test]
    fn webview_output_validates_options_and_requires_all_symbols() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
    EB_EXPORT uint32_t electrobunStartWebviewOutput(uint32_t id,uint32_t kind,const char *path,
                                                     const char *options,void (*wake)(uint64_t),uint64_t *token) {
        record("unexpected start\n");return 4;
    }
    "#,
        );
        for settings in [
            PageSettings {
                width: f64::NAN,
                ..LETTER
            },
            PageSettings {
                height: 14401.,
                ..LETTER
            },
            PageSettings {
                margin_left: 576.,
                ..LETTER
            },
            PageSettings {
                margin_bottom: -1.,
                ..LETTER
            },
        ] {
            assert_eq!(settings.encode(), Err(DesktopError::InvalidArgument));
        }
        for path in ["relative.png", "/dir/doc.pdf", "C:/a\0b.png"] {
            assert!(matches!(
                core.start_webview_output(1, WebviewOutput::PngSnapshot { path }, None),
                Err(DesktopError::InvalidArgument)
            ));
        }
        assert_eq!(
            core.webview_output_capabilities(1),
            Err(DesktopError::Unavailable)
        );
        assert!(matches!(
            core.start_webview_output(1, WebviewOutput::PrintDialog { settings: None }, None),
            Err(DesktopError::Unavailable)
        ));
        drop(core);
        assert_eq!(fs::read_to_string(log).unwrap(), "unload\n");
    }

    #[test]
    fn save_as_wakes_early_and_keeps_results_until_release() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
    #ifdef _WIN32
    #define ROOT "C:/"
    #else
    #define ROOT "/"
    #endif
    static int open_dialog;
    static const uint64_t token = ((uint64_t)1 << 48) + 9;
    EB_EXPORT uint32_t electrobunSaveAs(uint32_t id, const char *folder, const char *name, const char *extensions, void (*wake)(uint64_t), uint64_t *out) {
        if (open_dialog) return 8;
        if (id != 8 || strcmp(folder, ROOT) || strcmp(name, "a b") || strcmp(extensions, "txt,tar.gz") || !wake) return 5;
        open_dialog = 1;
        *out = token;
        wake(token);
        return 0;
    }
    EB_EXPORT uint32_t electrobunReadSaveAs(uint32_t id, uint64_t t, uint8_t *dst, uint32_t cap, uint32_t *len) {
        if (id != 8 || t != token || !open_dialog) return 6;
        const char path[] = ROOT "a,\xe9\x9b\xaa.txt";
        *len = sizeof(path) - 1;
        if (!dst && !cap) return 7;
        if (cap != *len || !dst) return 5;
        memcpy(dst, path, *len);
        return 0;
    }
    EB_EXPORT uint32_t electrobunCancelSaveAs(uint32_t id, uint64_t t) {
        record("cancel\n");
        return id == 8 && t == token ? 0 : 6;
    }
    EB_EXPORT uint32_t electrobunReleaseSaveAs(uint32_t id, uint64_t t) {
        if (id != 8 || t != token || !open_dialog) return 6;
        record("release\n");
        open_dialog = 0;
        return 0;
    }
    "#,
        );
        static WAKE: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        extern "C" fn wake(token: u64) {
            WAKE.store(token, Ordering::Release);
        }
        let root = if cfg!(windows) { "C:/" } else { "/" };
        let options = SaveAsOptions {
            starting_folder: root,
            filename: "a b",
            extensions: &["txt", "tar.gz"],
        };
        let mut save = core.save_as(8, options, Some(wake)).unwrap();
        assert_eq!(save.token(), (1 << 48) + 9);
        assert_eq!(WAKE.load(Ordering::Acquire), save.token());
        assert!(matches!(
            core.save_as(8, options, Some(wake)),
            Err(DesktopError::WouldBlock)
        ));
        let expected = PathBuf::from(root).join("a,雪.txt");
        assert_eq!(save.read().unwrap(), expected);
        save.cancel().unwrap();
        assert_eq!(save.read().unwrap(), expected);
        save.release().unwrap();
        assert_eq!(save.token(), 0);
        assert_eq!(save.read(), Err(DesktopError::InvalidHandle));
        drop(save);
        drop(core);
        assert_eq!(
            fs::read_to_string(log).unwrap(),
            "cancel\nrelease\nunload\n"
        );
    }

    #[test]
    fn save_as_pending_cancellation_and_drop_are_nonblocking() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
    static int cancelled;
    EB_EXPORT uint32_t electrobunSaveAs(uint32_t id, const char *f, const char *n, const char *x, void (*wake)(uint64_t), uint64_t *out) {
        if (*f || *n || *x || wake) return 5;
        *out = id;
        cancelled = 0;
        return 0;
    }
    EB_EXPORT uint32_t electrobunReadSaveAs(uint32_t id, uint64_t t, uint8_t *dst, uint32_t cap, uint32_t *len) {
        if (id == 2) return 6;
        if (id == 3) { *len = 131073; return 7; }
        if (id == 4) { *len = 2; if (!dst) return 7; dst[0] = '/'; dst[1] = 0; return 0; }
        if (id == 5) { *len = 2; if (!dst) return 7; memcpy(dst, "..", 2); return 0; }
        if (id == 6) { *len = 2; if (!dst) return 7; dst[0] = '/'; dst[1] = 0xff; return 0; }
        if (id == 7) { *len = dst ? 3 : 2; return dst ? 0 : 7; }
        return cancelled ? 3 : 8;
    }
    EB_EXPORT uint32_t electrobunCancelSaveAs(uint32_t id, uint64_t t) {
        if (!cancelled && id == 1) record("cancel\n");
        cancelled = 1;
        return 0;
    }
    EB_EXPORT uint32_t electrobunReleaseSaveAs(uint32_t id, uint64_t t) {
        if (id == 2) return 6;
        if (!cancelled) return 8;
        if (id == 1) record("release\n");
        return 0;
    }
    "#,
        );
        let options = SaveAsOptions::default();
        let mut save = core.save_as(1, options, None).unwrap();
        assert_eq!(save.read(), Err(DesktopError::WouldBlock));
        assert_eq!(save.release(), Err(DesktopError::WouldBlock));
        save.cancel().unwrap();
        save.cancel().unwrap();
        assert_eq!(save.read(), Err(DesktopError::Cancelled));
        save.release().unwrap();
        drop(save);
        drop(core.save_as(1, options, None).unwrap());
        let mut stale = core.save_as(2, options, None).unwrap();
        assert_eq!(stale.read(), Err(DesktopError::InvalidHandle));
        assert_eq!(stale.release(), Err(DesktopError::InvalidHandle));
        drop(stale);
        for id in 3..=7 {
            let save = core.save_as(id, options, None).unwrap();
            assert_eq!(save.read(), Err(DesktopError::InvalidResponse));
        }
        drop(core);
        assert_eq!(
            fs::read_to_string(log).unwrap(),
            "cancel\nrelease\ncancel\nrelease\nunload\n"
        );
    }

    #[test]
    fn save_as_validates_inputs_and_requires_cleanup_symbols_before_opening() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
    EB_EXPORT uint32_t electrobunSaveAs(uint32_t id, const char *f, const char *n, const char *x, void (*wake)(uint64_t), uint64_t *out) {
        record("opened\n");
        return 4;
    }
    "#,
        );
        let defaults = SaveAsOptions::default();
        assert!(matches!(
            core.save_as(1, defaults, None),
            Err(DesktopError::Unavailable)
        ));
        assert!(matches!(
            core.save_as(0, defaults, None),
            Err(DesktopError::InvalidArgument)
        ));
        for filename in ["..", "x\0", "a/b", "a\\b", "x:y", &"雪".repeat(86)] {
            assert!(matches!(
                core.save_as(
                    1,
                    SaveAsOptions {
                        filename,
                        ..defaults
                    },
                    None
                ),
                Err(DesktopError::InvalidArgument)
            ));
        }
        for ext in ["", ".rs", "x\0", "x,y", "a..b", "bad*", &"a".repeat(64)] {
            assert!(matches!(
                core.save_as(
                    1,
                    SaveAsOptions {
                        extensions: &[ext],
                        ..defaults
                    },
                    None
                ),
                Err(DesktopError::InvalidArgument)
            ));
        }
        drop(core);
        assert_eq!(fs::read_to_string(log).unwrap(), "unload\n");
    }

    #[test]
    fn window_state_preserves_normal_geometry_across_transient_modes() {
        let normal = Rect::new(-1010.5, -120., 900., 600.);
        let area = Rect::new(-1440., -340., 1440., 900.);
        let label = "editor/雪\"";
        let mut state = WindowState::new(label, normal).unwrap();
        for mode in [
            WindowMode::Maximized,
            WindowMode::Minimized,
            WindowMode::Fullscreen,
        ] {
            state.observe(mode, Rect::default()).unwrap();
        }
        let invalid = Rect::new(f64::NAN, 0., 1., 1.);
        assert!(state.observe(WindowMode::Normal, invalid).is_err());
        let json = state.encode();
        assert!(WindowState::decode("other", &json).is_err());
        let mut saved = WindowState::decode(label, &json).unwrap();
        let placed = saved.fit(area).unwrap();
        assert_eq!(rect_values(placed.frame), rect_values(normal));
        assert!(placed.maximized);
        assert!(saved.fit(invalid).is_err());
        let shifted = saved.fit(Rect::new(-1440., -320., 1200., 700.)).unwrap();
        assert_eq!(rect_values(shifted.frame), [-1140., -220., 900., 600.]);
        saved.observe(WindowMode::Normal, area).unwrap();
        assert!(!saved.fit(area).unwrap().maximized);
    }

    #[test]
    fn window_state_rejects_unknown_schema_missing_values_and_invalid_bounds() {
        let json = r#"{"schemaVersion":1,"label":"a","normalBounds":{"x":0,"y":0,"width":1,"height":1},"maximized":false}"#;
        for bad in [
            json.replace(":1,", ":2,"),
            json.replace("\"x\":0,", ""),
            json.replace("\"x\":0,", "\"x\":0,\"x\":1,"),
            json.replace("\"width\":1", "\"width\":0"),
            json.replace("\"height\":1", "\"height\":1e999"),
            json.replace("false", "\"false\""),
            json.to_owned() + &" ".repeat(4096),
        ] {
            assert!(WindowState::decode("a", &bad).is_err());
        }
        for label in ["", "a\0b", &"雪".repeat(86)] {
            assert!(WindowState::new(label, Rect::new(0., 0., 1., 1.)).is_err());
        }
    }

    #[test]
    fn window_state_restores_from_core_selected_logical_work_area() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, _, core) = load_fixture(
            r#"
EB_EXPORT uint32_t electrobunBestDisplay(const double *d, uint32_t n, const double *r, uint32_t *i) {
    if (n != 2 || r[0] != -1010.5 || r[2] != 900) return 1;
    *i = 1;
    return 0;
}
"#,
        );
        let state = WindowState::decode("editor/雪", r#"{"schemaVersion":1,"label":"editor/\u96ea","normalBounds":{"x":-1010.5,"y":-120,"width":9e2,"height":600},"maximized":true,"future":1}"#).unwrap();
        let displays = [
            Display::default(),
            Display {
                work_area: Rect::new(0., 32., 800., 500.),
                scale_factor: 2.,
                ..Display::default()
            },
        ];
        assert!(matches!(
            state.restore(&core, &[]),
            Err(DesktopError::Unavailable)
        ));
        let placement = state.restore(&core, &displays).unwrap();
        assert_eq!(rect_values(placement.frame), [0., 32., 800., 500.]);
        assert!(placement.maximized);
    }

    #[test]
    fn login_item_distinguishes_approval_and_ignores_failed_outputs() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, _, core) = load_fixture(
            r#"
EB_EXPORT uint32_t electrobunGetLoginItem(uint32_t *out) {
    static uint32_t n = 0;
    *out = n++;
    return n == 6 ? 4 : 0;
}
EB_EXPORT uint32_t electrobunSetLoginItem(bool enabled, uint32_t *out) {
    static int denied = 0;
    *out = enabled ? 2 : 0;
    return enabled ? (denied++ ? 4 : 2) : 0;
}
"#,
        );
        use LoginItemState::*;
        for state in [Disabled, Enabled, RequiresApproval, NotFound] {
            assert_eq!(core.get_login_item(), Ok(state));
        }
        assert_eq!(core.get_login_item(), Err(DesktopError::InvalidResponse));
        assert_eq!(core.get_login_item(), Err(DesktopError::Failed));
        assert_eq!(
            core.set_login_item(true),
            Err(LoginItemError {
                status: DesktopError::Denied,
                state: Some(RequiresApproval),
            })
        );
        assert_eq!(core.set_login_item(true), Err(DesktopError::Failed.into()));
        assert_eq!(core.set_login_item(false), Ok(Disabled));
    }

    #[test]
    fn relaunch_validates_arguments_before_approval_and_never_quits_on_error() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture(
            r#"
EB_EXPORT uint32_t electrobunRelaunchApproved(const uint8_t *req, uint32_t len) {
    const char expected[] = "[\"\",\"--\",\"a b\",\"a b\",\"\\\"\"]";
    record("launch\n");
    if (len == 65536) return 0;
    return len == sizeof(expected) - 1 && !memcmp(req, expected, len) ? 0 : 4;
}
"#,
        );
        for arg in ["a\0b".into(), "x".repeat(65533), "\n".repeat(32767)] {
            assert_eq!(
                core.relaunch(&[&arg], || unreachable!()),
                Err(DesktopError::InvalidArgument)
            );
        }
        assert_eq!(
            core.relaunch(&[""; 4097], || unreachable!()),
            Err(DesktopError::InvalidArgument)
        );
        assert_eq!(core.relaunch(&[], || false), Err(DesktopError::Cancelled));
        assert_eq!(core.relaunch(&[], || true), Err(DesktopError::Failed));
        assert_eq!(
            core.relaunch(&["", "--", "a b", "a b", "\""], || true),
            Ok(())
        );
        assert_eq!(core.relaunch(&[&"x".repeat(65532)], || true), Ok(()));
        drop(core);
        assert_eq!(
            fs::read_to_string(log).unwrap(),
            "launch\nlaunch\nlaunch\nunload\n"
        );
    }

    #[test]
    fn lifecycle_extensions_are_optional() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, _, core) = load_fixture("");
        assert_eq!(core.get_login_item(), Err(DesktopError::Unavailable));
        assert_eq!(
            core.set_login_item(true),
            Err(DesktopError::Unavailable.into())
        );
        assert_eq!(
            core.relaunch(&[], || unreachable!()),
            Err(DesktopError::Unavailable)
        );
    }

    #[test]
    fn launch_wake_drains_duplicate_events_and_releases_primary_before_unload() {
        let _lock = TEST_LOCK.lock().unwrap();
        static WAKES: AtomicUsize = AtomicUsize::new(0);
        extern "C" fn wake() {
            WAKES.fetch_add(1, Ordering::Relaxed);
        }
        let (_dir, log, core) = load_fixture(
            r#"
EB_EXPORT uint32_t electrobunClaimInstance(const uint8_t *req, uint32_t len, uint32_t *primary) {
    *primary = 1; return 0;
}
EB_EXPORT uint32_t electrobunReleaseInstance(void) { record("release\n"); return 0; }
static uint32_t queued = 2;
EB_EXPORT uint32_t electrobunSetLaunchWakeHandler(void (*wake)(void)) {
    record(wake ? "attach\n" : "detach\n");
    if (wake && queued) wake();
    return 0;
}
EB_EXPORT uint32_t electrobunReadLaunchEvent(uint8_t *dst, uint32_t capacity, uint32_t *len) {
    const char event[] = "{\"kind\":\"url\",\"url\":\"demo://a%20b\"}";
    if (!queued) return 8;
    if (capacity == 0 && dst != NULL) return 5;
    *len = sizeof(event) - 1;
    if (capacity < *len) return 7;
    memcpy(dst, event, *len);
    --queued;
    return 0;
}
"#,
        );
        assert_eq!(
            core.claim_instance(&launch_app(), Some("work"), &[], None),
            Ok(InstanceRole::Primary)
        );
        core.set_launch_wake_handler(Some(wake)).unwrap();
        assert_eq!(WAKES.load(Ordering::Relaxed), 1);
        let expected = br#"{"kind":"url","url":"demo://a%20b"}"#;
        let mut buf = [0xcc; 128];
        for len in [0, expected.len() - 1] {
            assert_eq!(
                core.read_launch_event(&mut buf[..len]),
                Err(LaunchError::BufferTooSmall(expected.len()))
            );
            assert_eq!(buf, [0xcc; 128]);
        }
        for _ in 0..2 {
            let n = core.read_launch_event(&mut buf).unwrap();
            assert_eq!(&buf[..n], expected);
            assert_eq!(buf[n], 0xcc);
        }
        assert_eq!(
            core.read_launch_event(&mut buf),
            Err(LaunchError::WouldBlock)
        );
        core.set_launch_wake_handler(None).unwrap();
        core.set_launch_wake_handler(Some(wake)).unwrap();
        assert_eq!(WAKES.load(Ordering::Relaxed), 1);
        drop(core);
        assert_eq!(
            fs::read_to_string(log).unwrap(),
            "attach\ndetach\nattach\nrelease\ndetach\nunload\n"
        );
    }

    #[test]
    fn core_drop_shuts_down_before_the_native_library_unloads() {
        let _lock = TEST_LOCK.lock().unwrap();
        let (_dir, log, core) = load_fixture("");
        // An older Core without the optional desktop ABI must remain loadable.
        assert_eq!(
            core.notification_capabilities(),
            NotificationCapabilities::default()
        );
        assert_eq!(
            core.claim_instance(&launch_app(), None, &[], None),
            Err(LaunchError::Unavailable)
        );
        assert_eq!(
            core.set_launch_wake_handler(None),
            Err(LaunchError::Unavailable)
        );
        assert_eq!(
            core.read_launch_event(&mut []),
            Err(LaunchError::Unavailable)
        );
        assert!(matches!(
            core.start_sidecar("worker", &[], &[]),
            Err(SidecarError::Unavailable)
        ));
        assert!(core.list_window_ids().is_err());
        assert!(core.clipboard_read_png().is_err());
        assert!(core.set_notification_handler(None).is_err());
        assert!(
            !log.exists(),
            "loading the SDK called an updater entry point"
        );
        let request = core.updater_request_apply().unwrap();
        assert!(request.accepted);
        let state = core.updater_state().unwrap();
        assert!(state.approval.is_some());
        assert!(!state.quit_ready);
        core.updater_approve_apply("operation-1", "approval-1", false)
            .unwrap();
        assert_eq!(
            fs::read_to_string(&log).unwrap(),
            "configure\nrequest\nfree\nstate\nfree\nrequest\nfree\n"
        );
        drop(core);
        assert_eq!(
            fs::read_to_string(&log).unwrap(),
            "configure\nrequest\nfree\nstate\nfree\nrequest\nfree\nshutdown\nunload\n"
        );
    }

    #[test]
    fn rejects_missing_fields_wrong_types_duplicate_keys_and_unsupported_schemas() {
        for source in [
            "{}",
            "null",
            "[]",
            "{",
            r#"{"schemaVersion":2,"accepted":true,"operationId":"id","error":null}"#,
            r#"{"schemaVersion":1,"accepted":"true","operationId":"id","error":null}"#,
            r#"{"schemaVersion":1,"accepted":true,"operationId":null,"error":null}"#,
            r#"{"schemaVersion":1,"accepted":true,"operationId":"id"}"#,
            r#"{"schemaVersion":1,"accepted":true,"operationId":"id","error":"failure"}"#,
            r#"{"schemaVersion":1,"schemaVersion":1,"accepted":true,"operationId":"id","error":null}"#,
        ] {
            assert!(
                matches!(
                    UpdaterRequestResult::from_json(source),
                    Err(UpdaterError::InvalidResponse(_))
                ),
                "{source}"
            );
        }
        for source in [
            state_json(false).replace("\"quitReady\":false", "\"quitReady\":\"false\""),
            state_json(false).replace(
                "\"operationState\":\"awaitingApproval\"",
                "\"operationState\":\"quitNow\"",
            ),
            state_json(false).replace("\"revision\":18446744073709551615", "\"revision\":-1"),
            state_json(false).replace("\"operations\":[", "\"operations\":{\"items\":["),
        ] {
            assert!(matches!(
                UpdaterState::from_json(&source),
                Err(UpdaterError::InvalidResponse(_))
            ));
        }
        let rejection = UpdaterRequestResult::from_json(
            r#"{"schemaVersion":1,"accepted":false,"operationId":"id","error":"stale approval"}"#,
        );
        assert_eq!(
            rejection.unwrap_err(),
            UpdaterError::Rejected {
                operation_id: Some("id".into()),
                message: "stale approval".into()
            }
        );
        let overflow = events_json().replace("\"progress\":12.5", "\"progress\":1e999");
        assert!(matches!(
            UpdaterEvents::from_json(&overflow),
            Err(UpdaterError::InvalidResponse(_))
        ));
    }
}


#[cfg(test)]
mod rpc_transport_tests {
    use super::*;

    #[test]
    fn rpc_transport_config_defaults_and_explicit_modes() {
        for source in ["{}", r#"{"runtime":{}}"#, r#"{"runtime":{"rpcTransport":"websocket"}}"#, r#"{"other":{"rpcTransport":"native"}}"#] {
            assert_eq!(webview_host_transport_enabled_from_json(source), Ok(true));
        }
        assert_eq!(webview_host_transport_enabled_from_json(r#"{"runtime":{"rpcTransport":"native"}}"#), Ok(false));
        for source in ["not json", "[]", r#"{"runtime":null}"#, r#"{"runtime":{"rpcTransport":null}}"#, r#"{"runtime":{"rpcTransport":false}}"#, r#"{"runtime":{"rpcTransport":"Native"}}"#, r#"{"runtime":{"rpcTransport":""}}"#] {
            assert!(webview_host_transport_enabled_from_json(source).is_err(), "accepted {source}");
        }
    }
}

struct UiSymbols {
    create: unsafe extern "C" fn() -> u32,
    create_headless: unsafe extern "C" fn() -> u32,
    destroy: unsafe extern "C" fn(u32),
    scope_create: unsafe extern "C" fn(u32, u32) -> u32,
    scope_set_number: unsafe extern "C" fn(u32, u32, *const u8, usize, f64) -> u32,
    scope_set_bool: unsafe extern "C" fn(u32, u32, *const u8, usize, bool) -> u32,
    scope_set_string: unsafe extern "C" fn(u32, u32, *const u8, usize, *const u8, usize) -> u32,
    scope_set_action: unsafe extern "C" fn(u32, u32, *const u8, usize, u32) -> bool,
    poll_action: unsafe extern "C" fn(u32) -> u32,
    template_compile: unsafe extern "C" fn(u32, *const u8, usize) -> u32,
    template_mount: unsafe extern "C" fn(u32, u32, u32, u32, u32) -> u32,
    add_stylesheet: unsafe extern "C" fn(u32, *const u8, usize) -> usize,
    query_selector: unsafe extern "C" fn(u32, u32, *const u8, usize) -> u32,
    get_value: unsafe extern "C" fn(u32, u32, *mut usize) -> *const u8,
    set_value: unsafe extern "C" fn(u32, u32, *const u8, usize),
    get_rect: unsafe extern "C" fn(u32, u32, *mut f32) -> bool,
    attach_wgpu_view: unsafe extern "C" fn(u32, *mut c_void, *const std::os::raw::c_char) -> bool,
    detach_view: unsafe extern "C" fn(u32),
    update: unsafe extern "C" fn(u32, f64) -> bool,
    pointer: unsafe extern "C" fn(u32, u8, f32, f32, u8, u8),
    resize: unsafe extern "C" fn(u32, f32, f32, f32),
    request_frame: unsafe extern "C" fn(u32),
    host_frames: unsafe extern "C" fn(u32) -> u64,
}
impl UiSymbols {
    fn load(lib: &dynlib::DynamicLibrary) -> Result<Self, String> {
        Ok(Self {
            create: lib.symbol("ebui_create")?,
            create_headless: lib.symbol("ebui_create_headless")?,
            destroy: lib.symbol("ebui_destroy")?,
            scope_create: lib.symbol("ebui_scope_create")?,
            scope_set_number: lib.symbol("ebui_scope_set_number")?,
            scope_set_bool: lib.symbol("ebui_scope_set_bool")?,
            scope_set_string: lib.symbol("ebui_scope_set_string")?,
            scope_set_action: lib.symbol("ebui_scope_set_action")?,
            poll_action: lib.symbol("ebui_poll_action")?,
            template_compile: lib.symbol("ebui_template_compile")?,
            template_mount: lib.symbol("ebui_template_mount")?,
            add_stylesheet: lib.symbol("ebui_add_stylesheet")?,
            query_selector: lib.symbol("ebui_query_selector")?,
            get_value: lib.symbol("ebui_get_value")?,
            set_value: lib.symbol("ebui_set_value")?,
            get_rect: lib.symbol("ebui_get_rect")?,
            attach_wgpu_view: lib.symbol("ebui_attach_wgpu_view")?,
            detach_view: lib.symbol("ebui_detach_view")?,
            update: lib.symbol("ebui_update")?,
            pointer: lib.symbol("ebui_pointer")?,
            resize: lib.symbol("ebui_resize")?,
            request_frame: lib.symbol("ebui_request_frame")?,
            host_frames: lib.symbol("ebui_host_frames")?,
        })
    }
}

/// A GPU UI document. Bind names before mounting a template. Actions return
/// nonzero, application-defined tokens on your event loop. Drop the document
/// before removing the attached view.
pub struct GpuUi {
    _library: std::mem::ManuallyDrop<dynlib::DynamicLibrary>,
    api: UiSymbols,
    id: u32,
    scope: u32,
    attached: bool,
    _owner: std::marker::PhantomData<std::rc::Rc<()>>,
}
impl Drop for GpuUi {
    fn drop(&mut self) {
        unsafe {
            if self.attached {
                (self.api.detach_view)(self.id);
            }
            (self.api.destroy)(self.id);
            // The host may have pending events on the native loop.
            if !self.attached {
                std::mem::ManuallyDrop::drop(&mut self._library);
            }
        }
    }
}
impl GpuUi {
    pub fn new() -> Result<Self, String> {
        let path = resolve_bundle_paths()?
            .exe_dir
            .join(core_library_name().replace("ElectrobunCore", "ElectrobunUI"));
        Self::open(&path, false)
    }
    fn open(path: &std::path::Path, headless: bool) -> Result<Self, String> {
        let lib = dynlib::DynamicLibrary::open(&path.to_path_buf())?;
        let api = UiSymbols::load(&lib)?;
        unsafe {
            let id = if headless {
                (api.create_headless)()
            } else {
                (api.create)()
            };
            if id == 0 {
                return Err("Could not create GPU UI".into());
            }
            let scope = (api.scope_create)(id, 0);
            if scope == 0 {
                (api.destroy)(id);
                return Err("Could not create UI scope".into());
            }
            Ok(Self {
                _library: std::mem::ManuallyDrop::new(lib),
                api,
                id,
                scope,
                attached: false,
                _owner: std::marker::PhantomData,
            })
        }
    }
    pub fn attach(&mut self, core: &Core, view: u32) -> Result<(), String> {
        if self.attached {
            return Err("UI already attached".into());
        }
        let view = core.get_wgpu_view_pointer(view)?;
        let path = resolve_bundle_paths()?.exe_dir.join(wgpu_library_name());
        let dawn = to_c_string(&path.to_string_lossy(), "Dawn library")?;
        if !unsafe { (self.api.attach_wgpu_view)(self.id, view, dawn.as_ptr()) } {
            return Err("GPU UI attachment failed".into());
        }
        self.attached = true;
        Ok(())
    }
    pub fn set_number(&self, name: &str, x: f64) -> bool {
        unsafe {
            (self.api.scope_set_number)(self.id, self.scope, name.as_ptr(), name.len(), x) != 0
        }
    }
    pub fn set_bool(&self, name: &str, x: bool) -> bool {
        unsafe { (self.api.scope_set_bool)(self.id, self.scope, name.as_ptr(), name.len(), x) != 0 }
    }
    pub fn set_text(&self, name: &str, x: &str) -> bool {
        unsafe {
            (self.api.scope_set_string)(
                self.id,
                self.scope,
                name.as_ptr(),
                name.len(),
                x.as_ptr(),
                x.len(),
            ) != 0
        }
    }
    pub fn on(&self, name: &str, token: u32) -> bool {
        unsafe {
            (self.api.scope_set_action)(self.id, self.scope, name.as_ptr(), name.len(), token)
        }
    }
    pub fn poll_action(&self) -> Option<u32> {
        let v = unsafe { (self.api.poll_action)(self.id) };
        (v != 0).then_some(v)
    }
    pub fn mount(&self, html: &str, css: &str) -> Result<(), String> {
        unsafe {
            if !css.is_empty() && (self.api.add_stylesheet)(self.id, css.as_ptr(), css.len()) == 0 {
                return Err("Stylesheet failed".into());
            }
            let tpl = (self.api.template_compile)(self.id, html.as_ptr(), html.len());
            if tpl == 0 || (self.api.template_mount)(self.id, tpl, self.scope, 0, 0) == 0 {
                return Err("Template failed".into());
            }
        }
        Ok(())
    }
    fn node(&self, selector: &str) -> Option<u32> {
        let id =
            unsafe { (self.api.query_selector)(self.id, 0, selector.as_ptr(), selector.len()) };
        (id != 0).then_some(id)
    }
    pub fn value(&self, selector: &str) -> Option<String> {
        let node = self.node(selector)?;
        let mut len = 0;
        unsafe {
            let p = (self.api.get_value)(self.id, node, &mut len);
            if p.is_null() {
                return None;
            }
            Some(String::from_utf8_lossy(std::slice::from_raw_parts(p, len)).into_owned())
        }
    }
    pub fn set_value(&self, selector: &str, x: &str) -> bool {
        let Some(node) = self.node(selector) else {
            return false;
        };
        unsafe { (self.api.set_value)(self.id, node, x.as_ptr(), x.len()) }
        true
    }
    pub fn bounds(&self, selector: &str) -> Option<Rect> {
        let mut r = [0f32; 4];
        let node = self.node(selector)?;
        if !unsafe { (self.api.get_rect)(self.id, node, r.as_mut_ptr()) } {
            return None;
        }
        Some(Rect::new(
            r[0] as f64,
            r[1] as f64,
            r[2] as f64,
            r[3] as f64,
        ))
    }
    pub fn position_webview(
        &self,
        core: &Core,
        id: u32,
        selector: &str,
        masks_json: &str,
    ) -> Result<(), String> {
        core.resize_webview(
            id,
            self.bounds(selector).ok_or("Missing webview slot")?,
            masks_json,
        )
    }
    pub fn resize(&self, w: f32, h: f32, scale: f32) {
        unsafe { (self.api.resize)(self.id, w, h, scale) }
    }
    pub fn update(&self, seconds: f64) -> bool {
        unsafe { (self.api.update)(self.id, seconds) }
    }
    pub fn pointer(&self, kind: u8, x: f32, y: f32) {
        unsafe { (self.api.pointer)(self.id, kind, x, y, 0, 0) }
    }
    pub fn request_frame(&self) {
        unsafe { (self.api.request_frame)(self.id) }
    }
    pub fn frames(&self) -> u64 {
        unsafe { (self.api.host_frames)(self.id) }
    }
}

#[test]
fn native_gpu_ui() {
    let Ok(path) = std::env::var("ELECTROBUN_UI_TEST_LIB") else {
        return;
    };
    let u = GpuUi::open(std::path::Path::new(&path), true).unwrap();
    assert!(
        u.on("bump", 17)
            && u.set_number("count", 0.)
            && u.set_text("label", "Test")
            && u.set_bool("hidden", true)
    );
    u.mount(r#"<button id="btn" onclick={bump}>{label} {count}</button><input id="field"><div id="slot" class:hide={hidden}></div>"#,"button{display:block;width:90px;height:45px}#slot{width:60px;height:40px}.hide{display:none}").unwrap();
    u.resize(320., 240., 1.);
    u.update(0.);
    assert!(u.set_value("#field", "café"));
    assert_eq!(u.value("#field").as_deref(), Some("café"));
    let r = u.bounds("#btn").unwrap();
    for i in [1, 2] {
        u.pointer(i, r.x as f32 + 10., r.y as f32 + 10.)
    }
    assert_eq!(u.poll_action(), Some(17));
    assert_eq!(u.poll_action(), None);
    u.set_bool("hidden", false);
    u.update(0.1);
    assert_eq!(u.bounds("#slot").unwrap().width, 60.);
}
