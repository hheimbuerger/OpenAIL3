//! An FM music driver: what the Miles `.MDI` drivers for the AdLib and Sound Blaster cards did. It takes MIDI events (from the XMIDI sequencer, see
//! `Sequencer.Sink`), programs an emulated OPL chip (opl.zig) with the instruments of a Miles Global Timbre Library (`.AD` / `.OPL`) and renders
//! audio.
//!
//! The Global Timbre Library: an array of 6-byte entries (patch u8, bank u8, offset u32), ended by an entry with patch and bank 0xFF, then one
//! record per entry: u16 length (14 for a two-operator timbre, the length includes itself), i8 transpose, then the operators' OPL register values:
//! modulator AVEKM (0x20), KSL/total level (0x40), attack/decay (0x60), sustain/release (0x80), wave select (0xE0), the channel's feedback and
//! connection (0xC0), then the carrier's AVEKM, KSL/TL, AD, SR and wave select. Bank 0 holds the 128 melodic instruments (the MIDI program number),
//! bank 127 the percussion: the MIDI key on channel 10 selects the record, and its `transpose` is the key the instrument is played at.
//!
//! Voices: an OPL2 has 9 two-operator voices (mono), an OPL3 18 (stereo, panned by the channel's pan controller). A note takes a free voice, else the
//! oldest one that is already releasing, else the oldest one. Volume (note velocity, controllers 7 and 11) scales the carrier's level (and the
//! modulator's too in the additive connection); pitch bend is +-2 semitones.
//!
//! Timing: an event is applied when it arrives, before the next audio that `render` produces; the caller decides how often events and audio
//! are interleaved.
const std = @import("std");
const Opl3 = @import("opl.zig").Opl3;
const xmidi = @import("xmidi.zig");

pub const chip_rate: f64 = 49716; // the OPL's native sample rate (the F-number is relative to it)
const op_offsets = [9]u8{ 0, 1, 2, 8, 9, 10, 16, 17, 18 }; // the modulator's operator register offset per channel; the carrier's is +3
const PERCUSSION_CHANNEL = 9;
const PERCUSSION_BANK = 127;

/// One two-operator instrument as the library stores it.
pub const Timbre = struct {
    transpose: i8,
    mod_avekm: u8,
    mod_ksltl: u8,
    mod_ad: u8,
    mod_sr: u8,
    mod_ws: u8,
    fb_c: u8,
    car_avekm: u8,
    car_ksltl: u8,
    car_ad: u8,
    car_sr: u8,
    car_ws: u8,
};

pub const Bank = struct {
    pub const Entry = struct { patch: u8, bank: u8, timbre: Timbre };
    entries: []Entry = &.{},

    /// Parses a Global Timbre Library image. Returns null when it is not one (records that are not two-operator timbres are skipped).
    pub fn parse(gpa: std.mem.Allocator, data: []const u8) ?Bank {
        var list: std.ArrayList(Entry) = .empty;
        var i: usize = 0;
        while (i + 6 <= data.len) : (i += 6) {
            const patch = data[i];
            const bank = data[i + 1];
            if (patch == 0xFF and bank == 0xFF) break;
            const off = std.mem.readInt(u32, data[i + 2 ..][0..4], .little);
            if (off + 14 > data.len) continue;
            const len = std.mem.readInt(u16, data[off..][0..2], .little);
            if (len != 14) continue;
            const r = data[off + 2 .. off + 14];
            list.append(gpa, .{ .patch = patch, .bank = bank, .timbre = .{
                .transpose = @bitCast(r[0]),
                .mod_avekm = r[1],
                .mod_ksltl = r[2],
                .mod_ad = r[3],
                .mod_sr = r[4],
                .mod_ws = r[5],
                .fb_c = r[6],
                .car_avekm = r[7],
                .car_ksltl = r[8],
                .car_ad = r[9],
                .car_sr = r[10],
                .car_ws = r[11],
            } }) catch {
                list.deinit(gpa);
                return null;
            };
        } else {
            list.deinit(gpa);
            return null; // no terminator
        }
        return .{ .entries = list.toOwnedSlice(gpa) catch return null };
    }

    pub fn deinit(self: *Bank, gpa: std.mem.Allocator) void {
        gpa.free(self.entries);
        self.entries = &.{};
    }

    pub fn find(self: *const Bank, patch: u8, bank: u8) ?*const Timbre {
        for (self.entries) |*e| if (e.patch == patch and e.bank == bank) return &e.timbre;
        return null;
    }
};

const VoiceState = enum { free, on, releasing };
const Voice = struct {
    state: VoiceState = .free,
    held: bool = false, // the key was released while the sustain pedal was down
    ch: u8 = 0, // the MIDI channel
    key: u8 = 0, // the key the sequence played (to find it again for the note-off)
    sound_key: u8 = 0, // the key it sounds at (transposed)
    vel: u8 = 0,
    timbre: Timbre = undefined,
    started: u64 = 0, // a counter, for "oldest"
};

const Channel = struct {
    program: u8 = 0,
    volume: u8 = 127, // controller 7
    expression: u8 = 127, // controller 11
    pan: u8 = 64, // controller 10
    bend: u16 = 0x2000,
    sustain: bool = false,
};

pub const Options = struct {
    /// An OPL3 (18 voices, stereo) or an OPL2 (9 voices, mono: the AdLib and the first Sound Blaster).
    opl3: bool = true,
};

pub const Fm = struct {
    gpa: std.mem.Allocator,
    opl: Opl3,
    opl3: bool,
    bank: Bank = .{},
    voices: [18]Voice = @splat(.{}),
    n_voices: usize,
    chans: [16]Channel = @splat(.{}),
    counter: u64 = 0,
    /// Events for an instrument the bank does not have (notes dropped), for reports.
    missing: u64 = 0,

    pub fn init(gpa: std.mem.Allocator, sample_rate: u32, opts: Options) error{OutOfMemory}!Fm {
        var fm = Fm{ .gpa = gpa, .opl = try Opl3.init(sample_rate), .opl3 = opts.opl3, .n_voices = if (opts.opl3) 18 else 9 };
        fm.resetChip();
        return fm;
    }

    pub fn deinit(self: *Fm) void {
        self.bank.deinit(self.gpa);
        self.opl.deinit();
    }

    /// Loads a Global Timbre Library (`SAMPLE.AD` / `SAMPLE.OPL`). Returns false when it is not one.
    pub fn loadBank(self: *Fm, data: []const u8) bool {
        const b = Bank.parse(self.gpa, data) orelse return false;
        self.bank.deinit(self.gpa);
        self.bank = b;
        return true;
    }

    fn write(self: *Fm, voice: usize, r: u16, v: u8) void { // a register of the voice's channel group (offset by the register set of the voice)
        self.opl.write(@as(u16, if (voice >= 9) 0x100 else 0) + r, v);
    }

    fn resetChip(self: *Fm) void {
        self.opl.write(0x01, 0x20); // enable the wave select registers
        if (self.opl3) {
            self.opl.write(0x105, 0x01); // OPL3 mode
            self.opl.write(0x104, 0x00); // no four-operator voices
        }
        self.opl.write(0xBD, 0x00); // no rhythm mode: percussion are ordinary voices
        for (0..18) |v| {
            if (v >= self.n_voices) break;
            self.write(v, 0xB0 + @as(u16, @intCast(v % 9)), 0);
        }
        self.voices = @splat(.{});
        self.chans = @splat(.{});
    }

    // -------------------------------------------------------------------------------------------- notes

    /// The frequency of a key with a bend in semitones, as the OPL's F-number and block.
    fn fnumBlock(key: f64) struct { fnum: u16, block: u8 } {
        const freq = 440.0 * std.math.pow(f64, 2.0, (key - 69.0) / 12.0);
        var block: u8 = 0;
        while (block < 7) : (block += 1) {
            const fnum = freq * @as(f64, @floatFromInt(@as(u32, 1) << @intCast(20 - @as(u32, block)))) / chip_rate;
            if (fnum < 1024) return .{ .fnum = @intFromFloat(@max(0, @round(fnum))), .block = block };
        }
        return .{ .fnum = 1023, .block = 7 };
    }

    fn bendSemitones(self: *const Fm, ch: u8) f64 {
        return (@as(f64, @floatFromInt(self.chans[ch].bend)) - 8192.0) / 8192.0 * 2.0;
    }

    /// Attenuation in OPL level steps (0.75 dB each) for the product of the volume factors (each 0..127).
    fn attenuation(vel: u8, vol: u8, expr: u8) u8 {
        if (vel == 0 or vol == 0 or expr == 0) return 63;
        const f = (@as(f64, @floatFromInt(vel)) / 127.0) * (@as(f64, @floatFromInt(vol)) / 127.0) * (@as(f64, @floatFromInt(expr)) / 127.0);
        const steps = -26.67 * std.math.log10(f);
        return @intFromFloat(std.math.clamp(@round(steps), 0, 63));
    }

    fn scaledLevel(ksltl: u8, atten: u8) u8 {
        const tl: u8 = @min(63, (ksltl & 0x3F) + atten);
        return (ksltl & 0xC0) | tl;
    }

    fn writeLevels(self: *Fm, v: usize) void {
        const vo = &self.voices[v];
        const c = &self.chans[vo.ch];
        const atten = attenuation(vo.vel, c.volume, c.expression);
        const off = op_offsets[v % 9];
        const additive = vo.timbre.fb_c & 1 != 0;
        self.write(v, 0x40 + off, if (additive) scaledLevel(vo.timbre.mod_ksltl, atten) else vo.timbre.mod_ksltl);
        self.write(v, 0x43 + off, scaledLevel(vo.timbre.car_ksltl, atten));
    }

    fn writePan(self: *Fm, v: usize) void {
        const vo = &self.voices[v];
        const pan = self.chans[vo.ch].pan;
        const sides: u8 = if (!self.opl3) 0 else if (pan < 43) 0x10 else if (pan > 85) 0x20 else 0x30;
        self.write(v, 0xC0 + @as(u16, @intCast(v % 9)), (vo.timbre.fb_c & 0x0F) | sides);
    }

    fn writeFrequency(self: *Fm, v: usize, key_on: bool) void {
        const vo = &self.voices[v];
        const fb = fnumBlock(@as(f64, @floatFromInt(vo.sound_key)) + self.bendSemitones(vo.ch));
        const c: u16 = @intCast(v % 9);
        self.write(v, 0xA0 + c, @truncate(fb.fnum));
        self.write(v, 0xB0 + c, (if (key_on) @as(u8, 0x20) else 0) | (fb.block << 2) | @as(u8, @intCast(fb.fnum >> 8)));
    }

    fn allocVoice(self: *Fm) usize {
        var best: usize = 0;
        var best_rank: u8 = 255;
        var best_age: u64 = std.math.maxInt(u64);
        for (self.voices[0..self.n_voices], 0..) |vo, i| {
            const rank: u8 = switch (vo.state) {
                .free => 0,
                .releasing => 1,
                .on => 2,
            };
            if (rank < best_rank or (rank == best_rank and vo.started < best_age)) {
                best = i;
                best_rank = rank;
                best_age = vo.started;
            }
        }
        return best;
    }

    fn noteOn(self: *Fm, ch: u8, key: u8, vel: u8) void {
        var t: ?*const Timbre = null;
        var sound_key: u8 = key;
        if (ch == PERCUSSION_CHANNEL) {
            t = self.bank.find(key, PERCUSSION_BANK);
            if (t) |tt| sound_key = @intCast(std.math.clamp(@as(i32, tt.transpose), 0, 127));
        } else {
            t = self.bank.find(self.chans[ch].program, 0);
            if (t) |tt| sound_key = @intCast(std.math.clamp(@as(i32, key) + tt.transpose, 0, 127));
        }
        const timbre = t orelse {
            self.missing += 1;
            return;
        };
        const v = self.allocVoice();
        const c: u16 = @intCast(v % 9);
        if (self.voices[v].state != .free) self.write(v, 0xB0 + c, 0); // key off, so the new note starts its attack
        self.counter += 1;
        self.voices[v] = .{ .state = .on, .ch = ch, .key = key, .sound_key = sound_key, .vel = vel, .timbre = timbre.*, .started = self.counter };
        const off = op_offsets[v % 9];
        self.write(v, 0x20 + off, timbre.mod_avekm);
        self.write(v, 0x60 + off, timbre.mod_ad);
        self.write(v, 0x80 + off, timbre.mod_sr);
        self.write(v, 0xE0 + off, timbre.mod_ws);
        self.write(v, 0x23 + off, timbre.car_avekm);
        self.write(v, 0x63 + off, timbre.car_ad);
        self.write(v, 0x83 + off, timbre.car_sr);
        self.write(v, 0xE3 + off, timbre.car_ws);
        self.writeLevels(v);
        self.writePan(v);
        self.writeFrequency(v, true);
    }

    fn release(self: *Fm, v: usize) void {
        self.voices[v].state = .releasing;
        self.voices[v].held = false;
        self.writeFrequency(v, false);
    }

    fn noteOff(self: *Fm, ch: u8, key: u8) void {
        for (self.voices[0..self.n_voices], 0..) |*vo, i| {
            if (vo.state != .on or vo.held or vo.ch != ch or vo.key != key) continue;
            if (self.chans[ch].sustain) vo.held = true else self.release(i);
            return;
        }
    }

    fn allNotesOff(self: *Fm, ch: u8) void {
        for (self.voices[0..self.n_voices], 0..) |*vo, i| if (vo.state == .on and vo.ch == ch) self.release(i);
    }

    // -------------------------------------------------------------------------------------------- the MIDI side

    /// One MIDI event (the status byte with its channel, then one or two data bytes).
    pub fn event(self: *Fm, status: u8, d1: u8, d2: u8) void {
        const ch: u8 = status & 0x0F;
        switch (status & 0xF0) {
            0x80 => self.noteOff(ch, d1),
            0x90 => if (d2 == 0) self.noteOff(ch, d1) else self.noteOn(ch, d1, d2),
            0xC0 => self.chans[ch].program = d1 & 0x7F,
            0xE0 => {
                self.chans[ch].bend = @as(u16, d1 & 0x7F) | (@as(u16, d2 & 0x7F) << 7);
                for (self.voices[0..self.n_voices], 0..) |vo, i| if (vo.state == .on and vo.ch == ch) self.writeFrequency(i, true);
            },
            0xB0 => self.controller(ch, d1, d2),
            else => {},
        }
    }

    fn controller(self: *Fm, ch: u8, num: u8, val: u8) void {
        const c = &self.chans[ch];
        switch (num) {
            7 => {
                c.volume = val;
                self.relevel(ch);
            },
            11 => {
                c.expression = val;
                self.relevel(ch);
            },
            10 => {
                c.pan = val;
                for (self.voices[0..self.n_voices], 0..) |vo, i| if (vo.state != .free and vo.ch == ch) self.writePan(i);
            },
            64 => {
                c.sustain = val >= 64;
                if (!c.sustain) {
                    for (self.voices[0..self.n_voices], 0..) |vo, i| if (vo.state == .on and vo.held and vo.ch == ch) self.release(i);
                }
            },
            120, 123 => self.allNotesOff(ch),
            121 => {
                c.volume = 127;
                c.expression = 127;
                c.pan = 64;
                c.bend = 0x2000;
                c.sustain = false;
            },
            else => {},
        }
    }

    fn relevel(self: *Fm, ch: u8) void {
        for (self.voices[0..self.n_voices], 0..) |vo, i| if (vo.state == .on and vo.ch == ch) self.writeLevels(i);
    }

    /// The sink for `xmidi.Sequencer`: `Sequencer.init(gpa, fm.sink())`.
    pub fn sink(self: *Fm) xmidi.Sink {
        return .{ .ctx = self, .send = sinkSend };
    }

    fn sinkSend(ctx: ?*anyopaque, _: f64, status: u8, d1: u8, d2: u8) void {
        const self: *Fm = @ptrCast(@alignCast(ctx.?));
        self.event(status, d1, d2);
    }

    // -------------------------------------------------------------------------------------------- audio

    /// Renders `out.len / 2` stereo frames (interleaved) and adds them to what `out` holds (saturating).
    pub fn mixInto(self: *Fm, out: []i16) void {
        var tmp: [2048]i16 = undefined;
        var done: usize = 0;
        while (done < out.len) {
            const n = @min(tmp.len, out.len - done);
            self.opl.generate(tmp[0..n]);
            for (0..n) |i| {
                const s = @as(i32, out[done + i]) + @as(i32, tmp[i]);
                out[done + i] = @intCast(std.math.clamp(s, -32768, 32767));
            }
            done += n;
        }
    }

    /// Voices that are playing or dying away (for reports).
    pub fn activeVoices(self: *const Fm) usize {
        var n: usize = 0;
        for (self.voices[0..self.n_voices]) |v| n += @intFromBool(v.state != .free);
        return n;
    }

    /// Renders `out.len / 2` stereo frames, replacing what `out` holds.
    pub fn render(self: *Fm, out: []i16) void {
        self.opl.generate(out);
    }
};

// ------------------------------------------------------------------------------------------------ tests

/// A Global Timbre Library with the given (patch, bank, transpose) entries, every record the same simple organ-like timbre.
fn testBank(buf: []u8, entries: []const [3]u8) []u8 {
    var n: usize = 0;
    const base: u32 = @intCast(entries.len * 6 + 2);
    for (entries, 0..) |e, i| {
        buf[n] = e[0];
        buf[n + 1] = e[1];
        std.mem.writeInt(u32, buf[n + 2 ..][0..4], base + @as(u32, @intCast(i)) * 14, .little);
        n += 6;
    }
    buf[n] = 0xFF;
    buf[n + 1] = 0xFF;
    n += 2;
    for (entries) |e| {
        std.mem.writeInt(u16, buf[n..][0..2], 14, .little);
        buf[n + 2] = e[2]; // transpose
        const body = [_]u8{ 0x21, 0x10, 0xF0, 0x77, 0x00, 0x01, 0x21, 0x00, 0xF0, 0x77, 0x00 }; // additive, full-level carrier
        @memcpy(buf[n + 3 ..][0..11], &body);
        n += 14;
    }
    return buf[0..n];
}

fn peakOf(out: []const i16) i32 {
    var peak: i32 = 0;
    for (out) |s| peak = @max(peak, @as(i32, @intCast(@abs(@as(i32, s)))));
    return peak;
}

test "a bank parses and finds its timbres" {
    var buf: [512]u8 = undefined;
    const data = testBank(&buf, &.{ .{ 0, 0, 0 }, .{ 40, 127, 60 } });
    var bank = Bank.parse(std.testing.allocator, data).?;
    defer bank.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), bank.entries.len);
    try std.testing.expectEqual(@as(i8, 60), bank.find(40, 127).?.transpose);
    try std.testing.expect(bank.find(1, 0) == null);
    try std.testing.expect(Bank.parse(std.testing.allocator, "not a bank") == null);
}

test "key 69 is 440 Hz in the F-number and block" {
    const fb = Fm.fnumBlock(69);
    const hz = @as(f64, @floatFromInt(fb.fnum)) * chip_rate / @as(f64, @floatFromInt(@as(u32, 1) << @intCast(20 - @as(u32, fb.block))));
    try std.testing.expectApproxEqAbs(@as(f64, 440), hz, 1.0);
}

test "a note sounds, a quieter one is quieter, and key-off lets it die" {
    var buf: [512]u8 = undefined;
    const data = testBank(&buf, &.{.{ 0, 0, 0 }});
    var fm = try Fm.init(std.testing.allocator, 44100, .{});
    defer fm.deinit();
    try std.testing.expect(fm.loadBank(data));
    var out: [2 * 2048]i16 = undefined;

    fm.event(0x90, 60, 127);
    fm.render(&out);
    const loud = peakOf(&out);
    try std.testing.expect(loud > 500);

    fm.event(0x80, 60, 0);
    for (0..40) |_| fm.render(&out);
    try std.testing.expect(peakOf(&out) < 200);

    fm.event(0x90, 60, 30); // soft
    fm.render(&out);
    try std.testing.expect(peakOf(&out) < loud);
    fm.event(0xB0, 123, 0); // all notes off
}

test "percussion is selected by the key on channel 10 and sounds at its transpose" {
    var buf: [512]u8 = undefined;
    const data = testBank(&buf, &.{ .{ 38, 127, 48 }, .{ 0, 0, 0 } });
    var fm = try Fm.init(std.testing.allocator, 44100, .{});
    defer fm.deinit();
    try std.testing.expect(fm.loadBank(data));
    fm.event(0x99, 38, 100);
    try std.testing.expectEqual(@as(u8, 48), fm.voices[0].sound_key);
    var out: [2 * 1024]i16 = undefined;
    fm.render(&out);
    try std.testing.expect(peakOf(&out) > 500);
    fm.event(0x99, 99, 100); // a key the bank has no percussion for
    try std.testing.expectEqual(@as(u64, 1), fm.missing);
}

test "more notes than voices steal the oldest voice" {
    var buf: [512]u8 = undefined;
    const data = testBank(&buf, &.{.{ 0, 0, 0 }});
    var fm = try Fm.init(std.testing.allocator, 44100, .{ .opl3 = false });
    defer fm.deinit();
    try std.testing.expect(fm.loadBank(data));
    for (0..10) |i| fm.event(0x90, @intCast(40 + i), 100); // 9 voices, 10 notes
    try std.testing.expectEqual(@as(u8, 49), fm.voices[0].key); // the first voice now plays the tenth note
}

test "the sequencer plays through the FM driver" {
    var buf: [512]u8 = undefined;
    const data = testBank(&buf, &.{.{ 0, 0, 0 }});
    var fm = try Fm.init(std.testing.allocator, 44100, .{});
    defer fm.deinit();
    try std.testing.expect(fm.loadBank(data));
    var seq = xmidi.Sequencer.init(std.testing.allocator, fm.sink());
    defer seq.deinit();
    var xbuf: [128]u8 = undefined;
    const xmi = xmidi.testXmi(&xbuf, &.{ 0x90, 60, 100, 100, 0xFF, 0x2F, 0 }, null);
    try std.testing.expect(seq.load(0, xmi));
    seq.update(0);
    seq.start(0);
    seq.update(0);
    var out: [2 * 2048]i16 = undefined;
    fm.render(&out);
    try std.testing.expect(peakOf(&out) > 500);
}

// A timbre bank shipped with a game cannot be part of this repository: set OPENAIL3_TEST_BANK to such a file (.AD / .OPL) to check it.
test "a game's timbre bank, when given, loads and has melodic and percussion instruments" {
    const gpa = std.testing.allocator;
    const path = std.testing.environ.getAlloc(gpa, "OPENAIL3_TEST_BANK") catch |e| switch (e) {
        error.EnvironmentVariableMissing => return error.SkipZigTest,
        else => return e,
    };
    defer gpa.free(path);
    const data = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, gpa, .limited(1 << 20));
    defer gpa.free(data);
    var bank = Bank.parse(gpa, data) orelse return error.NotATimbreLibrary;
    defer bank.deinit(gpa);
    try std.testing.expect(bank.find(0, 0) != null); // the first General MIDI program
    try std.testing.expect(bank.find(38, PERCUSSION_BANK) != null); // the snare drum
}
