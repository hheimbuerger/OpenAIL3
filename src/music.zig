//! Music, ready to use: an XMI sequencer, the FM driver with a timbre bank and an optional MIDI recorder, connected, and a render function that runs
//! the sequencer on the audio clock. This is what an application needs of Miles' MIDI side: load tunes, start, branch, fade, and add `render` to
//! the output of the sample mixer.
//!
//! Two ways to drive it:
//!   - `render(out)`: the audio clock. The sequencer advances with the samples being made, in steps of 128 frames (3 ms), so the notes are where
//!     the music says whatever the pace of the application's loop. Use this when you play to a device.
//!   - `update(now_s)` and `mixInto(out)`: your own clock (a game clock for a file rendering that must not depend on real time). Do not mix the two
//!     on one `Music`.
//!
//! A `Music` is allocated by `create` and must stay where it is (the sequencer's sink points to it).
const std = @import("std");
const fm_mod = @import("fm.zig");
const xmidi = @import("xmidi.zig");
const smf = @import("smf.zig");

/// The sequencer advances this many frames per step in `render`.
pub const step_frames = 128;

pub const Options = struct {
    sample_rate: u32 = 44100,
    /// An OPL3 (Sound Blaster Pro 2 / 16: 18 voices, stereo) or an OPL2 (AdLib: 9 voices, mono).
    opl3: bool = true,
    /// A Miles Global Timbre Library (`SAMPLE.AD` / `SAMPLE.OPL`) to play with. Null: no FM driver; the sequencer still runs (to record, or to trace).
    bank: ?[]const u8 = null,
    /// Collect every MIDI event for `midiFile`.
    record: bool = false,
};

pub const Music = struct {
    gpa: std.mem.Allocator,
    sample_rate: u32,
    fm: ?fm_mod.Fm = null,
    seq: xmidi.Sequencer,
    recorder: ?smf.Recorder = null,
    /// `render`'s clock in seconds; negative until the first call, which goes on from where the sequencer is.
    clock: f64 = -1,

    /// Fails with `error.BadBank` when `opts.bank` is not a timbre library.
    pub fn create(gpa: std.mem.Allocator, opts: Options) error{ OutOfMemory, BadBank }!*Music {
        const self = try gpa.create(Music);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .sample_rate = opts.sample_rate, .seq = xmidi.Sequencer.init(gpa, .{ .ctx = self, .send = send }) };
        if (opts.bank) |data| {
            var f = try fm_mod.Fm.init(gpa, opts.sample_rate, .{ .opl3 = opts.opl3 });
            if (!f.loadBank(data)) {
                f.deinit();
                return error.BadBank;
            }
            self.fm = f;
        }
        if (opts.record) self.recorder = .{};
        return self;
    }

    pub fn destroy(self: *Music) void {
        self.seq.deinit();
        if (self.fm) |*f| f.deinit();
        if (self.recorder) |*r| r.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    fn send(ctx: ?*anyopaque, t: f64, status: u8, d1: u8, d2: u8) void {
        const self: *Music = @ptrCast(@alignCast(ctx.?));
        if (self.fm) |*f| f.event(status, d1, d2);
        if (self.recorder) |*r| r.add(self.gpa, t, status, d1, d2);
    }

    /// Advances the sequencer to `now_s` (seconds on your clock), for `mixInto`.
    pub fn update(self: *Music, now_s: f64) void {
        self.seq.update(now_s);
    }

    /// Adds the FM audio of the next `out.len / 2` frames to `out` (interleaved stereo), without moving the sequencer.
    pub fn mixInto(self: *Music, out: []i16) void {
        if (self.fm) |*f| f.mixInto(out);
    }

    /// Adds the next `out.len / 2` frames of music to `out` (typically what the sample mixer just wrote), with the sequencer on the audio clock.
    pub fn render(self: *Music, out: []i16) void {
        if (self.clock < 0) self.clock = self.seq.clock / xmidi.ticks_per_sec; // a tune started before the first call waits at 0
        const total = out.len / 2;
        var done: usize = 0;
        while (done < total) {
            const n: usize = @min(step_frames, total - done); // (without the type this is a u8 and n * 2 wraps to 0)
            self.seq.update(self.clock);
            self.mixInto(out[done * 2 ..][0 .. n * 2]);
            self.clock += @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(self.sample_rate));
            done += n;
        }
    }

    /// The sequencer's clock in seconds (0 before the first update).
    pub fn clockSeconds(self: *const Music) f64 {
        return self.seq.clock / xmidi.ticks_per_sec;
    }

    pub fn hasFm(self: *const Music) bool {
        return self.fm != null;
    }

    /// The recorded events as a standard MIDI file (caller frees); null when recording is off or nothing was recorded.
    pub fn midiFile(self: *const Music) error{OutOfMemory}!?[]u8 {
        const r = self.recorder orelse return null;
        if (r.count() == 0) return null;
        return try r.toBytes(self.gpa);
    }
};

test "without a bank the sequencer runs and records, and render does not need an FM driver" {
    const gpa = std.testing.allocator;
    const m = try Music.create(gpa, .{ .record = true });
    defer m.destroy();
    try std.testing.expect(!m.hasFm());
    var out: [1000]i16 = @splat(7);
    m.render(&out); // 500 frames: four steps of 128, the last one short
    try std.testing.expectEqual(@as(i16, 7), out[0]);
    try std.testing.expectApproxEqAbs(@as(f64, 500) / 44100, m.clock, 1e-9);
    try std.testing.expect((try m.midiFile()) == null);
}

test "a bank that is not a timbre library is refused" {
    try std.testing.expectError(error.BadBank, Music.create(std.testing.allocator, .{ .bank = "not a bank" }));
}
