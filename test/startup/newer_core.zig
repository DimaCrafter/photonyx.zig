const p = @import("photonyx");

extern "C" fn function_of_newer_core() callconv(.c) void;

pub export fn provide_routes(_: *p.Router) void {
    function_of_newer_core();
}
