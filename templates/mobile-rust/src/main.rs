use std::ffi::{CStr, c_char};
use std::sync::atomic::{AtomicU8, Ordering};

// Hosts serialize calls and immediately copy each reply.
static COUNT: AtomicU8 = AtomicU8::new(0);
static VALUES: [[u8; 4]; 256] = {
    let mut strings = [[0; 4]; 256];
    let mut i = 0;
    while i < 256 {
        let n = i as u8;
        strings[i] = [b'0' + n / 100, b'0' + n / 10 % 10, b'0' + n % 10, 0];
        i += 1;
    }
    strings
};

#[unsafe(no_mangle)]
pub unsafe extern "C" fn electrobun_mobile_dispatch(message: *const c_char) -> *const c_char {
    let action = unsafe { CStr::from_ptr(message) }.to_bytes();
    let mut count = COUNT.load(Ordering::Relaxed);
    match action {
        b"bump" => count = count.saturating_add(1),
        b"reset" => count = 0,
        b"language" => return c"Rust".as_ptr(),
        value if value == "🐇".as_bytes() => return c"⚡".as_ptr(),
        _ => {}
    }
    COUNT.store(count, Ordering::Relaxed);
    let offset = if count >= 100 {
        0
    } else if count >= 10 {
        1
    } else {
        2
    };
    VALUES[count as usize][offset..].as_ptr().cast()
}
