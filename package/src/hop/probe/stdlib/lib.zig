export fn search(p: [*]const u8, n: usize, q: u32) u32 {
    var needle = q;
    var count: u32 = 0;
    for (p[0..n]) |b| {
        if (b == 10) {
            count += @intFromBool(needle == 0);
            needle = q;
        } else if ((b | 32) == (needle & 255)) needle >>= 8;
    }
    return count;
}
export fn mix(a: u32, b: u32) u32 {
    return (a & b) +% (((a ^ b) & 0xfefefefe) >> 1);
}
export fn blend(p: [*]const u32, n: usize, q: u32) u32 {
    var r = q;
    for (p[0 .. n / 4]) |b| r = mix(r, b);
    return r;
}
