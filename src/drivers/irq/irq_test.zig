//! Host tests for layer 3 wired interrupt delivery. A caller-owned model
//! records register accesses and never touches a real MMIO region or CSR.

const t = @import("std").testing;
const assert = @import("std").debug.assert;
const Registers = struct {
    const Row = struct { address: usize = 0, value: u32 = 0 };
    rows: [128]Row = @splat(.{}),
    len: usize = 0,
    writes: usize = 0,
    stuck_direct: bool = false,

    /// Read the last value stored at this register.
    pub fn read(self: *Registers, address: usize) u32 {
        for (self.rows[0..self.len]) |row| {
            if (row.address == address) return row.value;
        }
        return 0;
    }

    /// The test can emulate a controller with a hardwired delivery mode.
    pub fn write(self: *Registers, address: usize, input: u32) void {
        self.writes += 1;
        const value = if (address == 0 and self.stuck_direct) input & ~@as(u32, 4) else input;
        for (self.rows[0..self.len]) |*row| {
            if (row.address == address) {
                row.value = value;
                return;
            }
        }
        self.rows[self.len] = .{ .address = address, .value = value };
        self.len += 1;
    }
};

const File = struct {
    /// Accept the supervisor file size from the test controller.
    pub fn init(identities: u32) void {
        assert(identities == 255);
    }

    /// Wired interrupt numbers are reused as their message identities.
    pub fn setEnabled(id: u32, _: bool) void {
        assert(id == 33 or id == 97);
    }

    /// Return a local interrupt independent of any delivery context.
    pub fn claim() ?u32 {
        return 33;
    }
};

const Plic = @import("plic.zig").Plic(*Registers);
const Aplic = @import("aplic.zig").Aplic(*Registers, File);

test "PLIC activation uses the declared context and preserves adjacent enables" {
    var regs: Registers = .{};
    const plic = Plic{ .regs = &regs, .sources = 95 };
    const word = 0x2000 + 5 * 0x80 + 4;
    regs.write(word, 0xffffffff);
    regs.write(0x205000, 3);
    plic.initHart(5);
    try t.expectEqual(0, regs.read(word));
    try t.expectEqual(0, regs.read(0x205000));
    plic.enable(5, 33, 2);
    plic.enable(5, 34, 1);
    try t.expectEqual(2, regs.read(33 * 4));
    try t.expectEqual(6, regs.read(word));
    plic.disable(5, 33);
    try t.expectEqual(4, regs.read(word));
    try t.expect(plic.claim(5) == null);
    regs.write(0x205004, 34);
    try t.expectEqual(34, plic.claim(5).?);
    const writes = regs.writes;
    plic.complete(5, 34);
    try t.expectEqual(writes + 1, regs.writes);
    try t.expectEqual(34, regs.read(0x205004));
}

test "APLIC direct routing uses a per-hart IDC and the source field of CLAIMI" {
    var regs: Registers = .{};
    const aplic = Aplic{ .regs = &regs, .sources = 96, .identities = 0 };
    try aplic.init();
    try t.expectEqual(0x100, regs.read(0));
    aplic.initHart(3);
    try t.expectEqual(1, regs.read(0x4060));
    aplic.enable(3, 33, 1);
    try t.expectEqual(6, regs.read(33 * 4));
    try t.expectEqual((3 << 18) | 1, regs.read(0x3000 + 33 * 4));
    try t.expectEqual(33, regs.read(0x1edc));
    try t.expect(aplic.claim(3) == null);
    regs.write(0x407c, (33 << 16) | 1);
    try t.expectEqual(33, aplic.claim(3).?);
    const writes = regs.writes;
    aplic.complete(3, 33);
    try t.expectEqual(writes, regs.writes);
    aplic.disable(3, 33);
    try t.expectEqual(33, regs.read(0x1fdc));
}

test "APLIC message mode resamples level lines and leaves unrelated identities alone" {
    var regs: Registers = .{};
    const aplic = Aplic{ .regs = &regs, .sources = 96, .identities = 255 };
    try aplic.init();
    try t.expectEqual(0x104, regs.read(0));
    aplic.initHart(2);
    aplic.enable(2, 33, 1);
    try t.expectEqual((2 << 18) | 33, regs.read(0x3000 + 33 * 4));
    try t.expectEqual(33, aplic.claim(2).?);
    const writes = regs.writes;
    aplic.complete(2, 33);
    try t.expectEqual(33, regs.read(0x2000));
    aplic.complete(2, 127);
    try t.expectEqual(writes + 1, regs.writes);
    const before = regs.writes;
    aplic.enable(2, 97, 1);
    aplic.complete(2, 97);
    aplic.disable(2, 97);
    try t.expectEqual(before, regs.writes);
    aplic.disable(2, 33);
    try t.expectEqual(33, regs.read(0x1fdc));
    for (regs.rows[0..regs.len]) |row| try t.expect(row.address < 0x4000);
}

test "APLIC refuses a mismatched delivery mode before programming any source" {
    var regs: Registers = .{ .stuck_direct = true };
    const aplic = Aplic{ .regs = &regs, .sources = 96, .identities = 255 };
    try t.expectError(error.UnsupportedDelivery, aplic.init());
    try t.expectEqual(1, regs.writes);
    try t.expectEqual(0, regs.read(0));
}
