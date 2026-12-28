# Photonyx Zig bindings

Very WIP project.

## Quick start

1. Create new Zig library:

   ```sh
   mkdir my_controller
   cd my_controller
   zig init
   ```

2. Remove `main.zig` as binary artifact is not needed.
3. Install Photonyx dependency:

    ```sh
    zig fetch --save git+https://github.com/DimaCrafter/photonyx.zig
    ```

4. Replace `build.zig`:

    ```zig
    const std = @import("std");
    const photonyx = @import("photonyx");

    pub fn build(b: *std.Build) void {
        _ = photonyx.addModule(b, .{});
    }
    ```

## Tests

```sh
zig build test -Dcore=../photonyx/target/debug/photonyx
```

Without `-Dcore` the core is taken from `PATH`. Tests of durable jobs also need `-Dmysql=<path to libphotonyx_mysql.so>`
and `PHOTONYX_TEST_MYSQL_URL` or `PHOTONYX_TEST_MARIADB_URL`.

Tests in `test/` start it with a test module on a free port, so they check the library together with the core.
