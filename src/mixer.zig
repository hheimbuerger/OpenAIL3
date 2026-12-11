//! Digital sound: sample handles and a software mixer, the part of the Miles Audio Interface Library (AIL 3) behind `AIL_allocate_sample_handle`,
//! `AIL_start_sample` and friends, plus the streamed sample (`AIL_set_sample_address` with a double buffer) that video players use.
//!
//! The mixer renders interleaved 16-bit stereo at `out_rate`; the caller moves it to a device or a file. It holds no OS resources, allocates
//! nothing and makes no threads: `mix` is called by whoever has the output (a device callback, a pump on the main thread, an offline renderer),
//! and the other calls must not run at the same time as `mix` (the caller serializes them).
//!
//! A sample handle is a number (`SampleHandle`). The application allocates it, gives it data and settings, and starts and ends it. Which sound
//! gets a handle when all are busy is the application's decision, as with Miles. Sample data is 8-bit unsigned mono PCM that the caller owns
//! and keeps alive while the handle may play it.
const std = @import("std");

/// How many sample handles there are. (Miles takes the number from a preference.)
pub const N_SAMPLES = 32;

pub const SampleHandle = u32;

/// `AIL_sample_status`.
pub const Status = enum {
    /// Not allocated (`SMP_FREE`).
    free,
    /// Allocated and not playing: never started, ended, or played to its end (`SMP_DONE`).
    done,
    playing,
    /// Halted by `stop`; `resumeSample` goes on from there (`SMP_STOPPED`).
    stopped,
};

/// `AIL_register_EOS_callback`: called from inside `mix` when a sample has played to its end (not when the application ends it). It must not
/// call `mix`.
pub const EndCallback = struct {
    ctx: ?*anyopaque = null,
    call: *const fn (ctx: ?*anyopaque, mixer: *Mixer, handle: SampleHandle) void,
};

const Sample = struct {
    status: Status = .free,
    data: []const u8 = &.{},
    pos: f64 = 0, // in samples
    rate: u32 = 11025,
    volume: u32 = 127,
    pan: u32 = 64,
    loop_count: u32 = 1,
    plays_left: u32 = 1, // 0: until ended
    on_end: ?EndCallback = null,
};

/// The PCM of a streamed sample sits in a ring buffer the caller keeps filling; the mixer reads it through `read` (offset 0..size-1) at the stream's
/// rate and counts the bytes played, which is the stream's position (a video player's frame clock). 8-bit unsigned, mono or stereo.
pub const Stream = struct {
    pub const Reader = struct { ctx: ?*anyopaque, read: *const fn (ctx: ?*anyopaque, offset: u32) u8 };
    playing: bool = false,
    rate: u32 = 11025,
    stereo: bool = false,
    size: u32 = 0,
    pos: f64 = 0, // bytes played
    reader: ?Reader = null,
};

pub const Mixer = struct {
    out_rate: u32,
    samples: [N_SAMPLES]Sample = @splat(.{}),
    stream: Stream = .{},
    master: u32 = 127, // the digital master volume, 0..127
    acc: [2048]f32 = undefined, // scratch for `mix`

    pub fn init(out_rate: u32) Mixer {
        return .{ .out_rate = out_rate };
    }

    // -------------------------------------------------------------------------------------------- sample handles

    /// `AIL_allocate_sample_handle`; null when all are taken.
    pub fn allocateSample(self: *Mixer) ?SampleHandle {
        for (&self.samples, 0..) |*s, i| if (s.status == .free) {
            s.* = .{ .status = .done };
            return @intCast(i);
        };
        return null;
    }

    /// `AIL_release_sample_handle`.
    pub fn releaseSample(self: *Mixer, handle: SampleHandle) void {
        if (self.get(handle)) |s| s.* = .{};
    }

    /// `AIL_init_sample`: no data, 11025 Hz, full volume, centred, played once, no callback.
    pub fn initSample(self: *Mixer, handle: SampleHandle) void {
        if (self.get(handle)) |s| s.* = .{ .status = .done };
    }

    /// `AIL_set_sample_address`; the position goes back to the start.
    pub fn setAddress(self: *Mixer, handle: SampleHandle, data: []const u8) void {
        const s = self.get(handle) orelse return;
        s.data = data;
        s.pos = 0;
        if (data.len == 0) s.status = .done;
    }

    /// `AIL_set_sample_playback_rate`, in Hz.
    pub fn setPlaybackRate(self: *Mixer, handle: SampleHandle, rate: u32) void {
        if (self.get(handle)) |s| s.rate = rate;
    }

    /// `AIL_set_sample_volume`, 0..127.
    pub fn setVolume(self: *Mixer, handle: SampleHandle, volume: u32) void {
        if (self.get(handle)) |s| s.volume = @min(volume, 127);
    }

    /// `AIL_set_sample_pan`, 0..127 (0 = left, 127 = right).
    pub fn setPan(self: *Mixer, handle: SampleHandle, pan: i32) void {
        if (self.get(handle)) |s| s.pan = @intCast(std.math.clamp(pan, 0, 127));
    }

    /// `AIL_set_sample_loop_count`: how often the sample plays, 0 = until ended. On a playing sample it counts from the current pass.
    pub fn setLoopCount(self: *Mixer, handle: SampleHandle, count: u32) void {
        const s = self.get(handle) orelse return;
        s.loop_count = count;
        s.plays_left = count;
    }

    /// `AIL_sample_loop_count`: the passes left, including the current one (0 = until ended).
    pub fn loopCount(self: *const Mixer, handle: SampleHandle) u32 {
        return if (handle < N_SAMPLES) self.samples[handle].plays_left else 0;
    }

    /// `AIL_set_sample_position`, in bytes from the start of the data.
    pub fn setPosition(self: *Mixer, handle: SampleHandle, position: u32) void {
        const s = self.get(handle) orelse return;
        s.pos = @floatFromInt(@min(position, s.data.len -| 1));
    }

    /// `AIL_sample_position`.
    pub fn samplePosition(self: *const Mixer, handle: SampleHandle) u32 {
        return if (handle < N_SAMPLES) @intFromFloat(self.samples[handle].pos) else 0;
    }

    /// `AIL_start_sample`: plays from the start. Without data the sample stays done.
    pub fn start(self: *Mixer, handle: SampleHandle) void {
        const s = self.get(handle) orelse return;
        s.pos = 0;
        s.plays_left = s.loop_count;
        s.status = if (s.data.len == 0) .done else .playing;
    }

    /// `AIL_stop_sample`: halts; `resumeSample` goes on.
    pub fn stop(self: *Mixer, handle: SampleHandle) void {
        const s = self.get(handle) orelse return;
        if (s.status == .playing) s.status = .stopped;
    }

    /// `AIL_resume_sample`.
    pub fn resumeSample(self: *Mixer, handle: SampleHandle) void {
        const s = self.get(handle) orelse return;
        if (s.status == .stopped) s.status = .playing;
    }

    /// `AIL_end_sample`: done, and the data is no longer used.
    pub fn end(self: *Mixer, handle: SampleHandle) void {
        if (self.get(handle)) |s| s.status = .done;
    }

    pub fn status(self: *const Mixer, handle: SampleHandle) Status {
        return if (handle < N_SAMPLES) self.samples[handle].status else .free;
    }

    pub fn registerEndCallback(self: *Mixer, handle: SampleHandle, callback: ?EndCallback) void {
        if (self.get(handle)) |s| s.on_end = callback;
    }

    /// The sample behind an allocated handle.
    fn get(self: *Mixer, handle: SampleHandle) ?*Sample {
        if (handle >= N_SAMPLES or self.samples[handle].status == .free) return null;
        return &self.samples[handle];
    }

    /// `AIL_set_digital_master_volume`, 0..127.
    pub fn setMasterVolume(self: *Mixer, v: u32) void {
        self.master = @min(v, 127);
    }

    // -------------------------------------------------------------------------------------------- the stream

    /// Prepares a stream (stopping the previous one) and returns the half-buffer size of Miles' double buffer (0x4000).
    pub fn streamInit(self: *Mixer, rate: u32, stereo: bool) u32 {
        self.streamStop();
        self.stream.rate = if (rate == 0) 11025 else rate;
        self.stream.stereo = stereo;
        self.stream.pos = 0;
        return 0x4000;
    }

    /// Starts playing the ring buffer of `size` bytes behind `reader` from its start.
    pub fn streamStart(self: *Mixer, reader: Stream.Reader, size: u32) void {
        if (size == 0) return;
        self.stream.reader = reader;
        self.stream.size = size;
        self.stream.pos = 0;
        self.stream.playing = true;
    }

    pub fn streamStop(self: *Mixer) void {
        self.stream.playing = false;
    }

    /// Bytes played since the stream started (it stays after a stop, as it would for the finished sample).
    pub fn streamPosition(self: *const Mixer) u32 {
        return @truncate(@as(u64, @intFromFloat(self.stream.pos)));
    }

    /// Advance the stream as if `seconds` had been mixed, when no output runs (so a player that waits on the position does not wait forever).
    pub fn streamAdvance(self: *Mixer, seconds: f64) void {
        if (!self.stream.playing) return;
        const bpf: f64 = if (self.stream.stereo) 2 else 1;
        self.stream.pos += seconds * @as(f64, @floatFromInt(self.stream.rate)) * bpf;
    }

    fn streamByte(self: *const Mixer, byte_pos: u64) f32 {
        const r = self.stream.reader.?;
        const off: u32 = @intCast(byte_pos % self.stream.size);
        return (@as(f32, @floatFromInt(r.read(r.ctx, off))) - 128.0) / 128.0;
    }

    fn mixStream(self: *Mixer, frames: usize, mg: f32) void {
        if (self.stream.reader == null) return;
        const bpf: f64 = if (self.stream.stereo) 2 else 1; // bytes per source frame
        const step = @as(f64, @floatFromInt(self.stream.rate)) / @as(f64, @floatFromInt(self.out_rate)); // source frames per output frame
        for (0..frames) |i| {
            const sf = self.stream.pos / bpf; // source frame
            const idx: u64 = @intFromFloat(sf);
            const frac: f32 = @floatCast(sf - @as(f64, @floatFromInt(idx)));
            const b0: u64 = idx * @as(u64, @intFromFloat(bpf));
            const l0 = self.streamByte(b0);
            const l1 = self.streamByte(b0 + @as(u64, @intFromFloat(bpf)));
            const l = l0 + (l1 - l0) * frac;
            var r = l;
            if (self.stream.stereo) {
                const r0 = self.streamByte(b0 + 1);
                const r1 = self.streamByte(b0 + 3);
                r = r0 + (r1 - r0) * frac;
            }
            self.acc[i * 2] += l * mg;
            self.acc[i * 2 + 1] += r * mg;
            self.stream.pos += step * bpf;
        }
    }

    // -------------------------------------------------------------------------------------------- the mixer

    /// Mixes `out.len / 2` stereo frames (interleaved i16) from the playing samples and the stream.
    pub fn mix(self: *Mixer, out: []i16) void {
        var done: usize = 0;
        while (done < out.len) {
            const n = @min(self.acc.len, out.len - done);
            self.mixBlock(out[done..][0..n]);
            done += n;
        }
    }

    /// `mix` for at most as much as the scratch buffer holds.
    fn mixBlock(self: *Mixer, out: []i16) void {
        const frames = out.len / 2;
        @memset(self.acc[0 .. frames * 2], 0);
        const mg = @as(f32, @floatFromInt(self.master)) / 127.0;
        for (&self.samples, 0..) |*v, handle| {
            if (v.status != .playing) continue;
            const data = v.data;
            const step = @as(f64, @floatFromInt(v.rate)) / @as(f64, @floatFromInt(self.out_rate));
            const gain = @as(f32, @floatFromInt(v.volume)) / 127.0 * mg;
            const pan = @as(f32, @floatFromInt(v.pan));
            const gl = gain * @min(1.0, (127.0 - pan) / 63.5);
            const gr = gain * @min(1.0, pan / 63.5);
            const len_f: f64 = @floatFromInt(data.len);
            var i: usize = 0;
            while (i < frames) : (i += 1) {
                const idx: usize = @intFromFloat(v.pos);
                const frac: f32 = @floatCast(v.pos - @as(f64, @floatFromInt(idx)));
                const s0 = (@as(f32, @floatFromInt(data[idx])) - 128.0) / 128.0;
                const s1 = (@as(f32, @floatFromInt(data[@min(idx + 1, data.len - 1)])) - 128.0) / 128.0;
                const s = s0 + (s1 - s0) * frac;
                self.acc[i * 2] += s * gl;
                self.acc[i * 2 + 1] += s * gr;
                v.pos += step;
                if (v.pos >= len_f) { // the end of a pass
                    if (v.plays_left == 1) {
                        v.status = .done;
                        if (v.on_end) |cb| cb.call(cb.ctx, self, @intCast(handle));
                        break;
                    }
                    if (v.plays_left > 1) v.plays_left -= 1;
                    v.pos = @mod(v.pos, len_f);
                }
            }
        }
        if (self.stream.playing) self.mixStream(frames, mg);
        for (0..frames * 2) |i| out[i] = @intFromFloat(std.math.clamp(self.acc[i], -1.0, 1.0) * 32767.0);
    }
};

// ------------------------------------------------------------------------------------------------ tests

fn testSample(m: *Mixer, data: []const u8, loop_count: u32) SampleHandle {
    const h = m.allocateSample().?;
    m.setAddress(h, data);
    m.setLoopCount(h, loop_count);
    m.start(h);
    return h;
}

test "a sample plays once, is done, and calls the end callback" {
    var m = Mixer.init(11025);
    const data = [_]u8{ 255, 255, 255, 255 }; // full positive
    const h = testSample(&m, &data, 1);
    var ended: u32 = 0;
    const Count = struct {
        fn call(ctx: ?*anyopaque, _: *Mixer, _: SampleHandle) void {
            const n: *u32 = @ptrCast(@alignCast(ctx.?));
            n.* += 1;
        }
    };
    m.registerEndCallback(h, .{ .ctx = &ended, .call = Count.call });
    var out: [8]i16 = undefined; // 4 frames: exactly the sample's length
    m.mix(&out);
    try std.testing.expect(out[0] > 0); // audible on both sides
    try std.testing.expect(out[1] > 0);
    try std.testing.expectEqual(Status.done, m.status(h));
    try std.testing.expectEqual(@as(u32, 1), ended);
}

test "a loop count of 0 plays until ended; stop and resume keep the position" {
    var m = Mixer.init(11025);
    const data = [_]u8{ 200, 200, 200 };
    const h = testSample(&m, &data, 0);
    var out: [32]i16 = undefined;
    m.mix(&out);
    try std.testing.expectEqual(Status.playing, m.status(h));
    m.stop(h);
    const at = m.samplePosition(h);
    m.mix(&out);
    try std.testing.expectEqual(@as(i16, 0), out[0]);
    try std.testing.expectEqual(at, m.samplePosition(h));
    m.resumeSample(h);
    try std.testing.expectEqual(Status.playing, m.status(h));
    m.end(h);
    try std.testing.expectEqual(Status.done, m.status(h));
}

test "a loop count of n plays the sample n times, also across a long mix" {
    var m = Mixer.init(11025);
    const data: [1000]u8 = @splat(255);
    const h = testSample(&m, &data, 3);
    var out: [2 * 4000]i16 = undefined; // 4000 frames: more than one block, and more than the three passes
    m.mix(&out);
    try std.testing.expect(out[2 * 2999] > 0); // the last frame of the third pass
    try std.testing.expectEqual(@as(i16, 0), out[2 * 3000]);
    try std.testing.expectEqual(Status.done, m.status(h));
}

test "pan sends a sample to one side" {
    var m = Mixer.init(11025);
    const data = [_]u8{ 255, 255, 255, 255 };
    const h = testSample(&m, &data, 1);
    m.setPan(h, 127); // hard right
    var out: [8]i16 = undefined;
    m.mix(&out);
    try std.testing.expectEqual(@as(i16, 0), out[0]);
    try std.testing.expect(out[1] > 0);
}

test "handles run out and come back" {
    var m = Mixer.init(11025);
    for (0..N_SAMPLES) |_| try std.testing.expect(m.allocateSample() != null);
    try std.testing.expect(m.allocateSample() == null);
    m.releaseSample(5);
    try std.testing.expectEqual(Status.free, m.status(5));
    try std.testing.expectEqual(@as(?SampleHandle, 5), m.allocateSample());
}

test "the stream plays the ring at its rate and counts bytes" {
    var m = Mixer.init(22050);
    const ring = [_]u8{ 255, 255, 255, 255, 128, 128, 128, 128 };
    const Reader = struct {
        fn read(ctx: ?*anyopaque, off: u32) u8 {
            const r: *const [8]u8 = @ptrCast(@alignCast(ctx.?));
            return r[off];
        }
    };
    try std.testing.expectEqual(@as(u32, 0x4000), m.streamInit(22050, false));
    m.streamStart(.{ .ctx = @constCast(&ring), .read = Reader.read }, ring.len);
    var out: [8]i16 = undefined; // 4 frames at the stream's own rate = 4 bytes
    m.mix(&out);
    try std.testing.expectEqual(@as(u32, 4), m.streamPosition());
    try std.testing.expect(out[0] > 20000 and out[1] > 20000);
    m.mix(&out); // the next 4 bytes are silence (128)
    try std.testing.expectEqual(@as(u32, 8), m.streamPosition());
    try std.testing.expectEqual(@as(i16, 0), out[0]);
}
