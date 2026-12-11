//! An OPL3 (YMF262) chip, emulated by Nuked OPL3 (vendor/nuked-opl3, LGPL-2.1+). The chip is what the FM sound cards of the time had:
//! AdLib and the first Sound Blaster cards an OPL2 (YM3812, 9 two-operator voices, mono), the Sound Blaster Pro 2 and 16 an OPL3 (18 voices, stereo).
//! The OPL3 plays everything an OPL2 does, so one emulation serves both. Registers are written as the card's software wrote them: 0x000..0x0FF
//! and, on the OPL3, 0x100..0x1FF.
const std = @import("std");

extern fn openail3_opl_create(samplerate: u32) ?*anyopaque;
extern fn openail3_opl_destroy(chip: ?*anyopaque) void;
extern fn openail3_opl_reset(chip: ?*anyopaque, samplerate: u32) void;
extern fn openail3_opl_write(chip: ?*anyopaque, reg: u16, v: u8) void;
extern fn openail3_opl_generate(chip: ?*anyopaque, out: [*]i16, frames: u32) void;

pub const Opl3 = struct {
    chip: *anyopaque,

    /// `sample_rate`: the rate of the audio `generate` returns (the chip itself runs at 49716 Hz; the emulator resamples).
    pub fn init(sample_rate: u32) error{OutOfMemory}!Opl3 {
        return .{ .chip = openail3_opl_create(sample_rate) orelse return error.OutOfMemory };
    }

    pub fn deinit(self: *Opl3) void {
        openail3_opl_destroy(self.chip);
    }

    pub fn reset(self: *Opl3, sample_rate: u32) void {
        openail3_opl_reset(self.chip, sample_rate);
    }

    pub fn write(self: *Opl3, reg: u16, value: u8) void {
        openail3_opl_write(self.chip, reg, value);
    }

    /// Renders `out.len / 2` stereo frames (interleaved left, right).
    pub fn generate(self: *Opl3, out: []i16) void {
        openail3_opl_generate(self.chip, out.ptr, @intCast(out.len / 2));
    }
};

// ------------------------------------------------------------------------------------------------ tests

test "a programmed voice makes sound and key-off lets it die away" {
    var opl = try Opl3.init(44100);
    defer opl.deinit();
    opl.write(0x105, 1); // OPL3 mode on
    // channel 0: modulator (op 0x00) and carrier (op 0x03), the classic additive-synthesis test tone
    opl.write(0x20, 0x01); // modulator: multiple 1
    opl.write(0x40, 0x10); // modulator level
    opl.write(0x60, 0xF0); // attack fast, decay none
    opl.write(0x80, 0x77); // sustain, release
    opl.write(0x23, 0x01); // carrier: multiple 1
    opl.write(0x43, 0x00); // carrier at full level
    opl.write(0x63, 0xF0);
    opl.write(0x83, 0x77);
    opl.write(0xC0, 0x30 | 0x01); // both stereo outputs, additive connection
    opl.write(0xA0, 0x98); // F-number low (about 440 Hz at block 4)
    opl.write(0xB0, 0x31); // key on, block 4, F-number high

    var out: [2 * 2048]i16 = undefined;
    opl.generate(&out);
    var peak: i32 = 0;
    for (out) |s| peak = @max(peak, @as(i32, @intCast(@abs(@as(i32, s)))));
    try std.testing.expect(peak > 1000); // it is audible
    try std.testing.expect(out[2 * 1000] != 0 or out[2 * 1000 + 1] != 0);

    opl.write(0xB0, 0x11); // key off
    for (0..40) |_| opl.generate(&out); // about 1.8 s: the release has run out
    opl.generate(&out);
    peak = 0;
    for (out) |s| peak = @max(peak, @as(i32, @intCast(@abs(@as(i32, s)))));
    try std.testing.expect(peak < 200);
}

test "a chip that was never programmed is silent" {
    var opl = try Opl3.init(44100);
    defer opl.deinit();
    var out: [2 * 512]i16 = undefined;
    opl.generate(&out);
    for (out) |s| try std.testing.expectEqual(@as(i16, 0), s);
}
