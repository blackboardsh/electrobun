// Runtime callbacks that cannot safely marshal u64 across threads use a
// zero-argument readiness notification and check their pending requests.
pub const Plain = *const fn () callconv(.c) void;
pub const Token = *const fn (u64) callconv(.c) void;

pub const Wake = union(enum) {
    plain: Plain,
    token: Token,

    pub fn dispatch(self: Wake, token: u64) void {
        switch (self) {
            .plain => |call| call(),
            .token => |call| call(token),
        }
    }
};
