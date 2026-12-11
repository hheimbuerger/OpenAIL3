//! A recorder for MIDI events: collects what a sequencer sends and writes it as a standard MIDI file (format 0, one track), to hear a tune in any
//! player or to compare two runs.
const std = @import("std");
const xmidi = @import("xmidi.zig");

const Rec = struct { tick: u64, b: [3]u8, len: u8 };

pub const Recorder = struct {
    events: std.ArrayList(Rec) = .empty,
    /// The time (sequencer ticks) of the first event: the file starts there.
    origin: ?f64 = null,

    pub fn deinit(self: *Recorder, gpa: std.mem.Allocator) void {
        self.events.deinit(gpa);
    }

    /// One event, due at `t` (ticks of `xmidi.ticks_per_sec`, the time a sequencer's sink receives).
    pub fn add(self: *Recorder, gpa: std.mem.Allocator, t: f64, status: u8, d1: u8, d2: u8) void {
        const o = self.origin orelse blk: {
            self.origin = t;
            break :blk t;
        };
        const kind = status & 0xF0;
        self.events.append(gpa, .{ .tick = @intFromFloat(@max(0, t - o)), .b = .{ status, d1, d2 }, .len = if (kind == 0xC0 or kind == 0xD0) 2 else 3 }) catch {};
    }

    pub fn count(self: *const Recorder) usize {
        return self.events.items.len;
    }

    /// The file's bytes (caller frees). Empty when nothing was recorded.
    pub fn toBytes(self: *const Recorder, gpa: std.mem.Allocator) error{OutOfMemory}![]u8 {
        var track: std.ArrayList(u8) = .empty;
        defer track.deinit(gpa);
        // tempo 500000 us per quarter note with 60 ticks per quarter: 120 ticks per second, the sequencer's clock
        comptime std.debug.assert(xmidi.ticks_per_sec == 120);
        try track.appendSlice(gpa, &.{ 0x00, 0xFF, 0x51, 0x03, 0x07, 0xA1, 0x20 });
        var last: u64 = 0;
        for (self.events.items) |e| {
            const t = @max(e.tick, last);
            var v = t - last;
            var buf: [10]u8 = undefined;
            var n: usize = 0;
            buf[n] = @intCast(v & 0x7F);
            n += 1;
            v >>= 7;
            while (v != 0) : (v >>= 7) {
                buf[n] = @intCast((v & 0x7F) | 0x80);
                n += 1;
            }
            while (n > 0) {
                n -= 1;
                try track.append(gpa, buf[n]);
            }
            try track.appendSlice(gpa, e.b[0..e.len]);
            last = t;
        }
        try track.appendSlice(gpa, &.{ 0x00, 0xFF, 0x2F, 0x00 });

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.appendSlice(gpa, "MThd");
        try out.appendSlice(gpa, &.{ 0, 0, 0, 6, 0, 0, 0, 1, 0, 60 }); // header length 6, format 0, one track, 60 ticks per quarter note
        try out.appendSlice(gpa, "MTrk");
        try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToBig(u32, @as(u32, @intCast(track.items.len)))));
        try out.appendSlice(gpa, track.items);
        return out.toOwnedSlice(gpa);
    }
};

test "events become a format 0 file with variable-length delays" {
    const gpa = std.testing.allocator;
    var r = Recorder{};
    defer r.deinit(gpa);
    r.add(gpa, 1000, 0x90, 60, 100); // the first event is time 0, whatever its clock says
    r.add(gpa, 1000 + 200, 0xC1, 5, 0); // a program change: two bytes, 200 ticks later (two delay bytes: 0x81 0x48)
    try std.testing.expectEqual(@as(usize, 2), r.count());
    const bytes = try r.toBytes(gpa);
    defer gpa.free(bytes);
    try std.testing.expectEqualStrings("MThd", bytes[0..4]);
    const body = bytes[22..]; // after the header chunk (14), "MTrk" and its length (8)
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x90, 60, 100, 0x81, 0x48, 0xC1, 5, 0x00, 0xFF, 0x2F, 0x00 }, body[7..]);
}
