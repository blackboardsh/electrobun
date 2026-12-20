#![no_std]
#[panic_handler]
fn panic(_: &core::panic::PanicInfo) -> ! {
    core::arch::wasm32::unreachable()
}
#[no_mangle]
pub unsafe extern "C" fn search(p: *const u8, n: usize, q: u32) -> u32 {
    let mut needle = q;
    let mut count = 0;
    for &b in core::slice::from_raw_parts(p, n) {
        if b == 10 {
            count += (needle == 0) as u32;
            needle = q;
        } else if u32::from(b | 32) == (needle & 255) {
            needle >>= 8;
        }
    }
    count
}
#[no_mangle]
pub unsafe extern "C" fn blend(p: *const u32, n: usize, q: u32) -> u32 {
    let mut a = q;
    for &b in core::slice::from_raw_parts(p, n / 4) {
        a = (a & b) + (((a ^ b) & 0xfefefefe) >> 1);
    }
    a
}
