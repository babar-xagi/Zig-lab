const prelude = @import("prelude.zig");
const cell = @import("cell.zig");

export fn zk_eval(input: i64) callconv(.c) i64 {
    return prelude.base_offset + cell.run(input);
}
