//! Tests that run without the core, the rest is in `test/`

test {
    _ = @import("error.zig");
    _ = @import("jobs.zig");
    _ = @import("locals.zig");
    _ = @import("models/sql.zig");
    _ = @import("net.test.zig");
    _ = @import("param.zig");
    _ = @import("query_test.zig");
    _ = @import("rate_limit.test.zig");
    _ = @import("reader_test.zig");
    _ = @import("sse.zig");
    _ = @import("string_test.zig");
    _ = @import("time.zig");
    _ = @import("url.test.zig");
}
