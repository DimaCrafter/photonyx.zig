pub const QueryError = error{
    /// It is unknown whether the last statement was executed
    ConnectionLost,
    /// Any other error, the reason is logged by photonyx
    QueryFailed,
};

pub const WriteError = error{
    /// A primary or unique key already has this value
    Duplicate,
    /// A linked row does not exist, or the row is used by another one
    ForeignKey,
} || QueryError;

/// `QueryErrorKind` in photonyx/bindings
pub fn checkWrite(code: u8) WriteError!void {
    return switch (code) {
        0 => {},
        1 => error.Duplicate,
        2 => error.ForeignKey,
        4 => error.ConnectionLost,
        else => error.QueryFailed,
    };
}

pub fn check(code: u8) QueryError!void {
    return switch (code) {
        0 => {},
        4 => error.ConnectionLost,
        else => error.QueryFailed,
    };
}
