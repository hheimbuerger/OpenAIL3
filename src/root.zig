//! openail3: a portable re-implementation of the parts of the Miles Audio Interface Library (AIL 3) that DOS-era games use. It does not touch the
//! operating system: the application feeds it samples and XMI files and moves the output to a device (see README.md).
//!
//!   mixer   digital sound: sample handles (loops, volume, pan), a stereo software mixer, streamed samples
//!   xmidi   music: an XMIDI (.XMI) sequencer with loops, branches and fades that sends MIDI events to a sink
//!   opl     an OPL2/OPL3 FM chip (Nuked OPL3, LGPL-2.1+), the sound of the AdLib and Sound Blaster cards
//!   fm      an FM music driver: MIDI events and a Miles timbre bank (.AD/.OPL) in, audio from the OPL chip out
//!   smf     a recorder that writes the MIDI events a sequencer sends as a standard MIDI file
//!   music   the music side ready to use: sequencer + FM driver + recorder, and `render`, which runs the sequencer on the audio clock
pub const mixer = @import("mixer.zig");
pub const xmidi = @import("xmidi.zig");
pub const opl = @import("opl.zig");
pub const fm = @import("fm.zig");
pub const smf = @import("smf.zig");
pub const music = @import("music.zig");

pub const Mixer = mixer.Mixer;
pub const Sequencer = xmidi.Sequencer;
pub const Opl3 = opl.Opl3;
pub const Fm = fm.Fm;
pub const Music = music.Music;
pub const Recorder = smf.Recorder;

test {
    _ = mixer;
    _ = xmidi;
    _ = opl;
    _ = fm;
    _ = smf;
    _ = music;
}
