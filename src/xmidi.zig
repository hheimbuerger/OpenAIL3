//! XMIDI (.XMI) sequencer, the part of the Miles Audio Interface Library (AIL 3) that plays music: it reads an XMI file and sends the MIDI
//! events to a sink (a MIDI port, a software synthesizer, a file) at the right times. It makes no sound itself.
//!
//! What an XMI is: an IFF file with one FORM XMID per tune; its EVNT chunk is the event stream, and the optional RBRN chunk maps branch numbers to
//! positions in that stream. In the stream a byte < 0x80 is a delay in 1/120 s, a note-on carries its own duration (no note-offs), and controllers
//! 110..120 are instructions to the sequencer, not to the synthesizer. What the Miles sequencer (AIL 3.03) does with them, and so does this module:
//!   116 FOR(n)    remember this position; n = how many passes (0 = forever), up to 4 loops nested
//!   117 NEXT(v)   v >= 64: end of the loop body: jump back to the FOR position, or fall through when the passes are used up
//!   119 trigger   calls the application's trigger callback (`registerTriggerCallback`), which may branch
//!   120 marker    the target of a branch (the position comes from RBRN, the event itself does nothing; it is not sent to the synthesizer)
//!   110..115, 118 channel lock, voice protect, bank change, beat counter: only meaningful for the original's device drivers, dropped
//! A branch (`AIL_branch_index`) moves the position to the RBRN entry with that number at once, forgets the open loops and lets the notes that are
//! still sounding end on their own.
//!
//! Time: one clock in seconds, passed to `update` (the caller chooses: wall clock, audio clock, game clock). Event times handed to the sink are in
//! ticks of 1/120 s on that clock (`ticks_per_sec`).
const std = @import("std");

pub const N_SEQ = 8;
pub const ticks_per_sec: f64 = 120;
const MAX_NOTES = 256;
const N_LOOPS = 4;
const N_BRANCHES = 64;
const CATCH_UP_LIMIT: f64 = 240; // ticks (2 s): after a longer stall the sequence skips ahead instead of playing a burst

/// Where the MIDI events go: `send` is called with the time (ticks) the event is due, the status byte (with channel) and its data bytes (a
/// program change or channel pressure has only `d1`).
pub const Sink = struct {
    ctx: ?*anyopaque = null,
    send: *const fn (ctx: ?*anyopaque, t: f64, status: u8, d1: u8, d2: u8) void,
};

/// What the sequencer does, for traces (`Sequencer.trace`). `seq` is the sequence number, `at` the sequence's own time in seconds.
pub const Event = union(enum) {
    start: struct { seq: usize },
    stop: struct { seq: usize },
    /// The tune reached a trigger (controller 119) with the number `value`; the trigger callback is called after this.
    trigger: struct { seq: usize, value: u8, at: f64 },
    /// The position jumped to the branch point `id`. `from_trigger`: the trigger callback asked for it.
    branched: struct { seq: usize, id: i32, from_trigger: bool, at: f64 },
    /// A branch number the tune has no branch point for (nothing happens).
    branch_unknown: struct { seq: usize, id: i32 },
    fade: struct { seq: usize, seconds: u32 },
    /// The tune played to its end.
    ended: struct { seq: usize },
};
pub const Trace = struct {
    ctx: ?*anyopaque = null,
    event: *const fn (ctx: ?*anyopaque, ev: Event) void,
};

/// `AIL_register_trigger_callback`: called from inside `update` when a sequence reaches a trigger (controller 119), with the channel and the
/// controller's value. It may call `branch` on that sequence; the tune then goes on from the branch point at the trigger's time.
pub const TriggerCallback = struct {
    ctx: ?*anyopaque = null,
    call: *const fn (ctx: ?*anyopaque, sequencer: *Sequencer, seq: usize, channel: u8, value: u8) void,
};

/// Counters, for reports.
pub const Stats = struct { started: u64 = 0, triggers: u64 = 0, branches: u64 = 0, loop_jumps: u64 = 0, sent: u64 = 0 };

const Branch = struct { id: u16, offset: u32 };
const Note = struct { t: f64, ch: u8, key: u8 };
const Loop = struct { count: i32 = -1, start: usize = 0 }; // count -1: unused

const Seq = struct {
    loaded: bool = false,
    file: []u8 = &.{}, // owned
    ev: []const u8 = &.{}, // the EVNT data, inside `file`
    branches: [N_BRANCHES]Branch = undefined,
    n_branches: usize = 0,
    playing: bool = false,
    pos: usize = 0, // next event in `ev`
    t_next: f64 = 0, // when the event at `pos` is due, in ticks
    loops: [N_LOOPS]Loop = @splat(.{}),
    notes: [MAX_NOTES]Note = undefined, // pending note-offs
    n_notes: usize = 0,
    cc7: [16]u8 = @splat(127), // the channel volumes the tune set
    sent: [16]i16 = @splat(-1), // the volume last sent to the synthesizer (cc7 scaled)
    used: u16 = 0, // channels with notes or controllers
    volume: f32 = 127, // sequence volume (fadeOut ramps it down)
    fading: bool = false,
    /// Started before the first `update` (before the application's clock runs): it begins at that update, not at clock 0, or it would play the time up to now as a burst.
    needs_clock: bool = false,
    fade_from: f32 = 0,
    fade_t0: f64 = 0,
    fade_dur: f64 = 0,
};

pub const Sequencer = struct {
    gpa: std.mem.Allocator,
    sink: Sink,
    seqs: [N_SEQ]Seq = @splat(.{}),
    master: f32 = 127, // AIL_set_XMIDI_master_volume
    clock: f64 = 0, // ticks, as of the last `update`
    clocked: bool = false, // `update` has been called: `clock` means something
    stats: Stats = .{},
    trace: ?Trace = null,
    trigger_callbacks: [N_SEQ]?TriggerCallback = @splat(null), // apart from `seqs`: they survive a `load`
    in_trigger: ?usize = null, // the sequence whose trigger callback is running

    fn emit(self: *const Sequencer, ev: Event) void {
        if (self.trace) |t| t.event(t.ctx, ev);
    }

    fn indexOf(self: *const Sequencer, s: *const Seq) usize {
        return (@intFromPtr(s) - @intFromPtr(&self.seqs[0])) / @sizeOf(Seq);
    }

    pub fn init(gpa: std.mem.Allocator, sink: Sink) Sequencer {
        return .{ .gpa = gpa, .sink = sink };
    }

    pub fn deinit(self: *Sequencer) void {
        self.unloadAll();
    }

    fn send(self: *Sequencer, t: f64, status: u8, d1: u8, d2: u8) void {
        self.stats.sent += 1;
        self.sink.send(self.sink.ctx, t, status, d1, d2);
    }

    fn scaled(self: *const Sequencer, s: *const Seq, ch: usize) u8 {
        const v = @as(f32, @floatFromInt(s.cc7[ch])) * s.volume / 127.0 * self.master / 127.0;
        return @intFromFloat(std.math.clamp(@round(v), 0, 127));
    }

    /// Sends the channel volumes that changed (the tune's own volume controllers, the fade and the master volume all scale the same value).
    fn applyVolume(self: *Sequencer, s: *Seq, t: f64) void {
        for (0..16) |ch| {
            if (s.used & (@as(u16, 1) << @intCast(ch)) == 0) continue;
            const v = self.scaled(s, ch);
            if (s.sent[ch] != v) {
                s.sent[ch] = v;
                self.send(t, 0xB0 | @as(u8, @intCast(ch)), 7, v);
            }
        }
    }

    // -------------------------------------------------------------------------------------------- file

    fn be32(d: []const u8, p: usize) u32 {
        return std.mem.readInt(u32, d[p..][0..4], .big);
    }

    fn parseXmid(s: *Seq, from: usize, to: usize) bool {
        const d = s.file;
        var p = from;
        while (p + 8 <= to) {
            const size: usize = be32(d, p + 4);
            const body = p + 8;
            if (body + size > to) return false;
            if (std.mem.eql(u8, d[p..][0..4], "RBRN") and size >= 2) {
                const n = std.mem.readInt(u16, d[body..][0..2], .little);
                var i: usize = 0;
                while (i < n and i < N_BRANCHES and body + 2 + i * 6 + 6 <= body + size) : (i += 1) {
                    const q = body + 2 + i * 6;
                    s.branches[i] = .{ .id = std.mem.readInt(u16, d[q..][0..2], .little), .offset = std.mem.readInt(u32, d[q + 2 ..][0..4], .little) };
                    s.n_branches = i + 1;
                }
            } else if (std.mem.eql(u8, d[p..][0..4], "EVNT")) {
                s.ev = d[body .. body + size];
            }
            p = body + size + (size & 1);
        }
        return s.ev.len > 0;
    }

    fn walk(s: *Seq, from: usize, to: usize) bool {
        const d = s.file;
        var p = from;
        while (p + 12 <= to) {
            const size: usize = be32(d, p + 4);
            const body = p + 8;
            if (body + size > to) return false;
            if (std.mem.eql(u8, d[p..][0..4], "CAT ")) {
                if (walk(s, body + 4, body + size)) return true;
            } else if (std.mem.eql(u8, d[p..][0..4], "FORM") and std.mem.eql(u8, d[body..][0..4], "XMID")) {
                return parseXmid(s, body + 4, body + size);
            }
            p = body + size + (size & 1);
        }
        return false;
    }

    /// Loads an .XMI image into sequence `seq` (the data is copied). Only the first tune in it is used.
    /// Returns false when it is not a usable XMI.
    pub fn load(self: *Sequencer, seq: usize, file: []const u8) bool {
        if (seq >= N_SEQ) return false;
        self.unload(seq);
        const copy = self.gpa.dupe(u8, file) catch return false;
        self.seqs[seq] = .{ .file = copy };
        if (!walk(&self.seqs[seq], 0, copy.len)) {
            self.gpa.free(copy);
            self.seqs[seq] = .{};
            return false;
        }
        self.seqs[seq].loaded = true;
        return true;
    }

    pub fn isLoaded(self: *const Sequencer, seq: usize) bool {
        return seq < N_SEQ and self.seqs[seq].loaded;
    }

    fn unload(self: *Sequencer, seq: usize) void {
        if (!self.seqs[seq].loaded and self.seqs[seq].file.len == 0) return;
        self.silence(&self.seqs[seq]);
        if (self.seqs[seq].file.len > 0) self.gpa.free(self.seqs[seq].file);
        self.seqs[seq] = .{};
    }

    pub fn unloadAll(self: *Sequencer) void {
        for (0..N_SEQ) |i| self.unload(i);
    }

    // -------------------------------------------------------------------------------------------- sequencer

    fn readVlq(ev: []const u8, pos: *usize) ?u32 {
        var v: u32 = 0;
        while (pos.* < ev.len) {
            const b = ev[pos.*];
            pos.* += 1;
            v = (v << 7) | (b & 0x7F);
            if (b & 0x80 == 0) return v;
        }
        return null;
    }

    fn readDelay(s: *Seq) void {
        while (s.pos < s.ev.len and s.ev[s.pos] < 0x80) {
            s.t_next += @floatFromInt(s.ev[s.pos]);
            s.pos += 1;
        }
    }

    fn silence(self: *Sequencer, s: *Seq) void {
        for (s.notes[0..s.n_notes]) |n| self.send(self.clock, 0x80 | n.ch, n.key, 0);
        s.n_notes = 0;
        for (0..16) |ch| {
            if (s.used & (@as(u16, 1) << @intCast(ch)) == 0) continue;
            self.send(self.clock, 0xB0 | @as(u8, @intCast(ch)), 123, 0); // all notes off
            self.send(self.clock, 0xB0 | @as(u8, @intCast(ch)), 64, 0); // sustain off
        }
        s.sent = @splat(-1);
    }

    /// `AIL_branch_index`: the position of the RBRN entry `id`; unknown numbers do nothing. `t` is when the stream continues from there.
    fn branchTo(self: *Sequencer, s: *Seq, id: i32, t: f64, from_trigger: bool) void {
        for (s.branches[0..s.n_branches]) |b| {
            if (b.id != id) continue;
            if (b.offset >= s.ev.len) return;
            self.stats.branches += 1;
            s.pos = b.offset;
            s.t_next = t;
            for (&s.loops) |*l| l.count = -1;
            readDelay(s);
            self.emit(.{ .branched = .{ .seq = self.indexOf(s), .id = id, .from_trigger = from_trigger, .at = t / ticks_per_sec } });
            return;
        }
        self.emit(.{ .branch_unknown = .{ .seq = self.indexOf(s), .id = id } });
    }

    /// Controller 119.
    fn trigger(self: *Sequencer, s: *Seq, channel: u8, value: u8) void {
        const seq = self.indexOf(s);
        self.stats.triggers += 1;
        self.emit(.{ .trigger = .{ .seq = seq, .value = value, .at = s.t_next / ticks_per_sec } });
        const cb = self.trigger_callbacks[seq] orelse return;
        self.in_trigger = seq;
        defer self.in_trigger = null;
        cb.call(cb.ctx, self, seq, channel, value);
    }

    fn controller(self: *Sequencer, s: *Seq, ch: u8, num: u8, val: u8) void {
        switch (num) {
            7 => {
                s.cc7[ch] = val;
                const v = self.scaled(s, ch);
                if (s.sent[ch] != v) {
                    s.sent[ch] = v;
                    self.send(s.t_next, 0xB0 | ch, 7, v);
                }
            },
            116 => { // FOR
                for (&s.loops) |*l| if (l.count == -1) {
                    l.count = val;
                    l.start = s.pos;
                    break;
                };
            },
            117 => { // NEXT
                if (val < 64) return;
                var i: usize = N_LOOPS;
                while (i > 0) {
                    i -= 1;
                    const l = &s.loops[i];
                    if (l.count == -1) continue;
                    self.stats.loop_jumps += 1;
                    if (l.count == 0) { // forever
                        s.pos = l.start;
                    } else {
                        l.count -= 1;
                        if (l.count == 0) l.count = -1 else s.pos = l.start;
                    }
                    return;
                }
            },
            119 => self.trigger(s, ch, val),
            110...115, 118, 120 => {},
            else => self.send(s.t_next, 0xB0 | ch, num, val),
        }
    }

    /// Runs the event at `pos`, then reads the delay behind it.
    fn step(self: *Sequencer, s: *Seq) void {
        const ev = s.ev;
        const b = ev[s.pos];
        s.pos += 1;
        const ch: u8 = b & 0x0F;
        s.used |= @as(u16, 1) << @intCast(ch);
        switch (b & 0xF0) {
            0x90 => {
                if (s.pos + 2 > ev.len) return end(s);
                const key = ev[s.pos];
                const vel = ev[s.pos + 1];
                s.pos += 2;
                const dur = readVlq(ev, &s.pos) orelse return end(s);
                self.send(s.t_next, b, key, vel);
                if (s.n_notes < MAX_NOTES) {
                    s.notes[s.n_notes] = .{ .t = s.t_next + @as(f64, @floatFromInt(dur)), .ch = ch, .key = key };
                    s.n_notes += 1;
                }
            },
            0xC0, 0xD0 => {
                if (s.pos + 1 > ev.len) return end(s);
                self.send(s.t_next, b, ev[s.pos], 0);
                s.pos += 1;
            },
            0xB0 => {
                if (s.pos + 2 > ev.len) return end(s);
                const num = ev[s.pos];
                const val = ev[s.pos + 1];
                s.pos += 2; // before the controller acts: a loop or a branch moves the position, and it stays where they put it
                self.controller(s, ch, num, val);
            },
            0x80, 0xA0, 0xE0 => {
                if (s.pos + 2 > ev.len) return end(s);
                self.send(s.t_next, b, ev[s.pos], ev[s.pos + 1]);
                s.pos += 2;
            },
            else => switch (b) {
                0xFF => { // meta: the end of the track is the only one that matters
                    if (s.pos >= ev.len) return end(s);
                    const kind = ev[s.pos];
                    s.pos += 1;
                    const n = readVlq(ev, &s.pos) orelse return end(s);
                    s.pos += n;
                    if (kind == 0x2F) return end(s);
                },
                0xF0, 0xF7 => {
                    const n = readVlq(ev, &s.pos) orelse return end(s);
                    s.pos += n;
                },
                else => return end(s), // not an XMIDI stream we understand
            },
        }
        readDelay(s);
    }

    fn end(s: *Seq) void {
        s.pos = s.ev.len;
    }

    fn run(self: *Sequencer, s: *Seq, now: f64) void {
        while (true) {
            var oi: ?usize = null;
            for (s.notes[0..s.n_notes], 0..) |n, i| {
                if (oi == null or n.t < s.notes[oi.?].t) oi = i;
            }
            if (s.playing and s.pos >= s.ev.len) {
                s.playing = false;
                self.emit(.{ .ended = .{ .seq = self.indexOf(s) } });
            }
            if (oi) |i| {
                const n = s.notes[i];
                if (n.t <= now and (!s.playing or n.t <= s.t_next)) {
                    self.send(n.t, 0x80 | n.ch, n.key, 0);
                    s.notes[i] = s.notes[s.n_notes - 1];
                    s.n_notes -= 1;
                    continue;
                }
            }
            if (s.playing and s.t_next <= now) {
                self.step(s);
                continue;
            }
            break;
        }
    }

    /// Advances all playing sequences to `now_s` (seconds on the caller's clock).
    pub fn update(self: *Sequencer, now_s: f64) void {
        self.clock = now_s * ticks_per_sec;
        self.clocked = true;
        for (&self.seqs) |*s| {
            if (!s.loaded) continue;
            if (s.needs_clock) {
                s.needs_clock = false;
                s.t_next += self.clock; // it was started with the clock at 0: its first delay counts from now
            }
            if (s.playing and self.clock - s.t_next > CATCH_UP_LIMIT) s.t_next = self.clock;
            if (s.fading) {
                const f: f32 = @floatCast(@min(1.0, (self.clock - s.fade_t0) / s.fade_dur));
                s.volume = s.fade_from * (1.0 - f);
                if (f >= 1.0) s.fading = false;
                self.applyVolume(s, self.clock);
            }
            self.run(s, self.clock);
        }
    }

    // -------------------------------------------------------------------------------------------- the API (AIL_start_sequence and friends)

    pub fn start(self: *Sequencer, seq: usize) void {
        if (!self.isLoaded(seq)) return;
        const s = &self.seqs[seq];
        self.stats.started += 1;
        self.emit(.{ .start = .{ .seq = seq } });
        self.silence(s);
        s.playing = true;
        s.needs_clock = !self.clocked;
        s.pos = 0;
        s.t_next = self.clock;
        s.loops = @splat(.{});
        s.volume = 127;
        s.fading = false;
        s.used = 0xFFFF;
        s.sent = @splat(-1);
        self.applyVolume(s, self.clock);
        readDelay(s);
    }

    pub fn stop(self: *Sequencer, seq: usize) void {
        if (!self.isLoaded(seq)) return;
        const s = &self.seqs[seq];
        if (s.playing) self.emit(.{ .stop = .{ .seq = seq } });
        s.playing = false;
        s.fading = false;
        self.silence(s);
    }

    pub fn stopAll(self: *Sequencer) void {
        for (0..N_SEQ) |i| self.stop(i);
    }

    pub fn isPlaying(self: *const Sequencer, seq: usize) bool {
        return self.isLoaded(seq) and self.seqs[seq].playing;
    }

    pub fn registerTriggerCallback(self: *Sequencer, seq: usize, callback: ?TriggerCallback) void {
        if (seq < N_SEQ) self.trigger_callbacks[seq] = callback;
    }

    /// `AIL_branch_index`: goes on at once from the branch point `index` of the tune; nothing happens when the sequence is not playing.
    pub fn branch(self: *Sequencer, seq: usize, index: i32) void {
        if (!self.isLoaded(seq)) return;
        const s = &self.seqs[seq];
        if (!s.playing) return;
        const from_trigger = self.in_trigger == seq;
        self.branchTo(s, index, if (from_trigger) s.t_next else self.clock, from_trigger);
    }

    /// The sequence volume goes to 0 over `seconds` (the sequence keeps running, silently).
    pub fn fadeOut(self: *Sequencer, seq: usize, seconds: u32) void {
        if (!self.isLoaded(seq)) return;
        const s = &self.seqs[seq];
        self.emit(.{ .fade = .{ .seq = seq, .seconds = seconds } });
        if (seconds == 0) {
            s.volume = 0;
            s.fading = false;
            self.applyVolume(s, self.clock);
            return;
        }
        s.fading = true;
        s.fade_from = s.volume;
        s.fade_t0 = self.clock;
        s.fade_dur = @as(f64, @floatFromInt(seconds)) * ticks_per_sec;
    }

    /// `AIL_set_XMIDI_master_volume`, 0..127.
    pub fn setMasterVolume(self: *Sequencer, v: u32) void {
        self.master = @floatFromInt(@min(v, 127));
        for (&self.seqs) |*s| if (s.loaded) self.applyVolume(s, self.clock);
    }

    /// Unload everything and restore the defaults (a shutdown of the sound system).
    pub fn reset(self: *Sequencer) void {
        self.unloadAll();
        self.master = 127;
    }
};

// ------------------------------------------------------------------------------------------------ tests

const Recorder = struct {
    events: std.ArrayList([4]u8) = .empty,
    fn send(ctx: ?*anyopaque, _: f64, status: u8, d1: u8, d2: u8) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx.?));
        self.events.append(std.testing.allocator, .{ status, d1, d2, 0 }) catch unreachable;
    }
};

/// A minimal XMI: FORM XMID with an EVNT chunk (and an RBRN chunk when `branch_offset` is given).
pub fn testXmi(buf: []u8, evnt: []const u8, branch: ?struct { id: u16, offset: u32 }) []u8 {
    var n: usize = 0;
    const put = struct {
        fn f(b: []u8, at: *usize, bytes: []const u8) void {
            @memcpy(b[at.*..][0..bytes.len], bytes);
            at.* += bytes.len;
        }
    }.f;
    put(buf, &n, "FORM");
    const form_len_at = n;
    n += 4;
    put(buf, &n, "XMID");
    if (branch) |b| {
        put(buf, &n, "RBRN");
        std.mem.writeInt(u32, buf[n..][0..4], 8, .big);
        n += 4;
        std.mem.writeInt(u16, buf[n..][0..2], 1, .little);
        std.mem.writeInt(u16, buf[n + 2 ..][0..2], b.id, .little);
        std.mem.writeInt(u32, buf[n + 4 ..][0..4], b.offset, .little);
        n += 8;
    }
    put(buf, &n, "EVNT");
    std.mem.writeInt(u32, buf[n..][0..4], @intCast(evnt.len), .big);
    n += 4;
    put(buf, &n, evnt);
    if (evnt.len & 1 == 1) {
        buf[n] = 0;
        n += 1;
    }
    std.mem.writeInt(u32, buf[form_len_at..][0..4], @intCast(n - 8), .big);
    return buf[0..n];
}

test "a note-on is sent at its time and ends after its duration" {
    var rec = Recorder{};
    defer rec.events.deinit(std.testing.allocator);
    var seq = Sequencer.init(std.testing.allocator, .{ .ctx = &rec, .send = Recorder.send });
    defer seq.deinit();
    var buf: [128]u8 = undefined;
    // note C4 velocity 100, duration 10 ticks; then a 20 tick delay and the end of the track
    const xmi = testXmi(&buf, &.{ 0x90, 60, 100, 10, 20, 0xFF, 0x2F, 0 }, null);
    try std.testing.expect(seq.load(0, xmi));
    seq.update(0);
    seq.start(0);
    const before = rec.events.items.len; // the volume controllers sent by start
    seq.update(0.0);
    try std.testing.expectEqual(before + 1, rec.events.items.len);
    try std.testing.expectEqual([4]u8{ 0x90, 60, 100, 0 }, rec.events.items[before]);
    seq.update(0.2); // 24 ticks: the note is over
    try std.testing.expectEqual([4]u8{ 0x80, 60, 0, 0 }, rec.events.items[before + 1]);
    try std.testing.expect(!seq.isPlaying(0));
}

test "a branch jumps to its RBRN position and a FOR loop repeats" {
    var rec = Recorder{};
    defer rec.events.deinit(std.testing.allocator);
    var seq = Sequencer.init(std.testing.allocator, .{ .ctx = &rec, .send = Recorder.send });
    defer seq.deinit();
    var buf: [128]u8 = undefined;
    // 0: FOR(2) | 3: program change 5 | 5: NEXT | 8: marker target (offset 8): program change 9 | end
    const ev = [_]u8{ 0xB0, 116, 2, 0xC0, 5, 0xB0, 117, 127, 0xC0, 9, 0xFF, 0x2F, 0 };
    const xmi = testXmi(&buf, &ev, .{ .id = 3, .offset = 8 });
    try std.testing.expect(seq.load(0, xmi));
    seq.start(0);
    seq.update(1.0);
    var programs: [8]u8 = undefined;
    var n: usize = 0;
    for (rec.events.items) |e| if (e[0] == 0xC0) {
        programs[n] = e[1];
        n += 1;
    };
    try std.testing.expectEqualSlices(u8, &.{ 5, 5, 9 }, programs[0..n]); // the loop body twice, then on
    try std.testing.expectEqual(@as(u64, 2), seq.stats.loop_jumps); // both NEXTs are counted: the first jumps back, the second falls through

    // an immediate branch to 3 skips straight to the program change 9
    rec.events.clearRetainingCapacity();
    seq.start(0);
    seq.branch(0, 3);
    seq.update(2.0);
    n = 0;
    for (rec.events.items) |e| if (e[0] == 0xC0) {
        programs[n] = e[1];
        n += 1;
    };
    try std.testing.expectEqualSlices(u8, &.{9}, programs[0..n]);
}

test "fadeOut scales the channel volume down to 0" {
    var rec = Recorder{};
    defer rec.events.deinit(std.testing.allocator);
    var seq = Sequencer.init(std.testing.allocator, .{ .ctx = &rec, .send = Recorder.send });
    defer seq.deinit();
    var buf: [128]u8 = undefined;
    const xmi = testXmi(&buf, &.{ 0x90, 60, 100, 127, 127, 0xFF, 0x2F, 0 }, null);
    try std.testing.expect(seq.load(0, xmi));
    seq.update(0);
    seq.start(0);
    seq.fadeOut(0, 1);
    seq.update(1.0);
    var last_volume: i32 = -1;
    for (rec.events.items) |e| if (e[0] == 0xB0 and e[1] == 7) {
        last_volume = e[2];
    };
    try std.testing.expectEqual(@as(i32, 0), last_volume);
}

test "a trigger calls the application's callback, which can branch" {
    const Log = struct {
        triggers: u32 = 0,
        branched_to: i32 = -1,
        from_trigger: bool = false,
        fn event(ctx: ?*anyopaque, ev: Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (ev) {
                .trigger => self.triggers += 1,
                .branched => |b| {
                    self.branched_to = b.id;
                    self.from_trigger = b.from_trigger;
                },
                else => {},
            }
        }
        fn onTrigger(_: ?*anyopaque, sequencer: *Sequencer, seq: usize, _: u8, _: u8) void {
            sequencer.branch(seq, 3);
        }
    };
    var log = Log{};
    var rec = Recorder{};
    defer rec.events.deinit(std.testing.allocator);
    var seq = Sequencer.init(std.testing.allocator, .{ .ctx = &rec, .send = Recorder.send });
    seq.trace = .{ .ctx = &log, .event = Log.event };
    defer seq.deinit();
    var buf: [128]u8 = undefined;
    // a trigger (controller 119) at the start, a program change, then a branch target (offset 7) with another program change
    const ev = [_]u8{ 0xB0, 119, 0, 0xC0, 5, 0xC0, 9, 0xFF, 0x2F, 0 };
    const xmi = testXmi(&buf, &ev, .{ .id = 3, .offset = 5 });
    try std.testing.expect(seq.load(0, xmi));
    seq.registerTriggerCallback(0, .{ .call = Log.onTrigger });
    seq.start(0);
    seq.update(1.0);
    try std.testing.expectEqual(@as(u32, 1), log.triggers);
    try std.testing.expectEqual(@as(i32, 3), log.branched_to);
    try std.testing.expect(log.from_trigger);
    // the tune goes on with the first event at the branch point: only the program change there is sent
    var programs: [8]u8 = undefined;
    var n: usize = 0;
    for (rec.events.items) |e| if (e[0] == 0xC0) {
        programs[n] = e[1];
        n += 1;
    };
    try std.testing.expectEqualSlices(u8, &.{9}, programs[0..n]);
}

test "a tune started before the first update starts at that update, not as a burst" {
    var rec = Recorder{};
    defer rec.events.deinit(std.testing.allocator);
    var seq = Sequencer.init(std.testing.allocator, .{ .ctx = &rec, .send = Recorder.send });
    defer seq.deinit();
    var buf: [128]u8 = undefined;
    // note C4 for 10 ticks, a 100 tick delay, note D4: at 100 ticks (0.83 s) the second note comes
    const xmi = testXmi(&buf, &.{ 0x90, 60, 100, 10, 100, 0x90, 62, 100, 10, 0xFF, 0x2F, 0 }, null);
    try std.testing.expect(seq.load(0, xmi));
    seq.start(0); // started with no update yet
    const before = rec.events.items.len;
    seq.update(1.0); // the clock is now 1 s: 120 ticks that must not be played as a burst
    try std.testing.expectEqual(before + 1, rec.events.items.len); // the first note only
    seq.update(2.0); // 100 ticks after the first note
    try std.testing.expect(rec.events.items.len > before + 1);
}
