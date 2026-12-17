//! Safe Zig wrapper around the freestanding Flanterm framebuffer terminal.
//!
//! Isolates all C ABI declarations (`flanterm.h`, `flanterm_backends/fb.h`)
//! inside this driver module so core kernel logging interacts exclusively with
//! typed Zig slices.

const boot_info = @import("../../boot/boot_info.zig");

const FlantermContext = opaque {};

extern fn flanterm_fb_init(
    _malloc: ?*const fn (usize) callconv(.c) ?*anyopaque,
    _free: ?*const fn (?*anyopaque, usize) callconv(.c) void,
    framebuffer: [*]u32,
    width: usize,
    height: usize,
    pitch: usize,
    red_mask_size: u8,
    red_mask_shift: u8,
    green_mask_size: u8,
    green_mask_shift: u8,
    blue_mask_size: u8,
    blue_mask_shift: u8,
    canvas: ?[*]u32,
    ansi_colours: ?[*]u32,
    ansi_bright_colours: ?[*]u32,
    default_bg: ?*u32,
    default_fg: ?*u32,
    default_bg_bright: ?*u32,
    default_fg_bright: ?*u32,
    font: ?*anyopaque,
    font_width: usize,
    font_height: usize,
    font_spacing: usize,
    font_scale_x: usize,
    font_scale_y: usize,
    margin: usize,
    rotation: c_int,
) callconv(.c) ?*FlantermContext;

extern fn flanterm_write(ctx: *FlantermContext, buf: [*]const u8, count: usize) callconv(.c) void;
extern fn flanterm_get_dimensions(ctx: *FlantermContext, cols: *usize, rows: *usize) callconv(.c) void;

/// Active framebuffer console state. Protected externally by the logger leaf lock.
pub const FbConsole = struct {
    ctx: ?*FlantermContext = null,
    cols: usize = 0,
    rows: usize = 0,

    /// Initializes Flanterm over a 32-bpp linear framebuffer using its built-in static bump buffer.
    pub fn init(fb: boot_info.FramebufferInfo) FbConsole {
        // Flanterm's framebuffer backend operates natively on 32-bit pixels.
        if (fb.bpp != 32 or fb.width == 0 or fb.height == 0) {
            return .{};
        }

        var default_bg: u32 = 0x0010141A; // Deep slate background
        var default_fg: u32 = 0x00E6EDF3; // High-contrast off-white foreground

        const ctx = flanterm_fb_init(
            null,
            null,
            fb.virt_base.toManyPtr(u32),
            @intCast(fb.width),
            @intCast(fb.height),
            @intCast(fb.pitch),
            fb.red_mask_size,
            fb.red_mask_shift,
            fb.green_mask_size,
            fb.green_mask_shift,
            fb.blue_mask_size,
            fb.blue_mask_shift,
            null,
            null,
            null,
            &default_bg,
            &default_fg,
            null,
            null,
            null,
            0,
            0,
            1,
            0,
            0,
            8,
            0, // FLANTERM_FB_ROTATE_0
        );

        if (ctx) |c| {
            var cols: usize = 0;
            var rows: usize = 0;
            flanterm_get_dimensions(c, &cols, &rows);
            return .{
                .ctx = c,
                .cols = cols,
                .rows = rows,
            };
        }
        return .{};
    }

    /// Returns true if the framebuffer terminal is initialized and active.
    pub fn isActive(self: *const FbConsole) bool {
        return self.ctx != null;
    }

    /// Writes UTF-8 / ANSI-escaped bytes to the framebuffer console.
    pub fn write(self: *FbConsole, bytes: []const u8) void {
        if (self.ctx) |c| {
            if (bytes.len == 0) return;
            flanterm_write(c, bytes.ptr, bytes.len);
        }
    }
};
