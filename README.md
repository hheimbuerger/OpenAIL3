# OpenAIL3

A portable re-implementation, in Zig, of parts of the Miles Audio Interface Library (AIL 3, later called the Miles Sound System).

OpenAIL3 was written to [port the audio of Z](https://github.com/hheimbuerger/zud) (The Bitmap Brothers, 1996), a DOS game built with AIL 3.03. This is not a clean-room implementation: how Miles behaves was worked out by studying Z, which has AIL linked into it.
It implements the parts Z needs; much of the rest of AIL 3 is missing (see [How complete it is](#how-complete-it-is)).

OpenAIL3 renders audio into your buffers; playing them is up to your application, so it works with whatever audio output you already use. It needs nothing beyond the Zig standard library, libc and one vendored C file (Nuked OPL3), so it builds for Windows, Linux and macOS.

OpenAIL3 is not affiliated with or endorsed by John Miles, RAD Game Tools or the OpenMiles project.

## Background

AIL 3 was developed from 1993 to around 1998, for DOS and for Windows. The DOS version mixed digital samples, played music from XMI files and drove the sound card through its `.DIG` and `.MDI` drivers.

John Miles wrote the Audio Interface Library for DOS games. It became the Miles Sound System, which RAD Game Tools took over in 1995 and developed further; their [version history](https://www.radgametools.com/msshist.htm) lists what changed from release to release. Epic Games bought RAD, Miles included, in 2021.

Related projects:

- **AIL 2** (DOS) has been open source since 2000, released by John Miles himself as open-source freeware on [his site](http://www.ke5fx.com/); [this repository](https://github.com/Tronix286/AIL2) holds a copy with his release note.
- **[OpenMiles](https://github.com/maci0/openmiles)** is a drop-in replacement for `mss32.dll`, the Windows Miles Sound System, version 3 and later.

OpenMiles sets out to replace the Windows DLL, and a port of a DOS game needs things that this leaves out:

- **Music through FM synthesis.** On Windows, Miles passed the notes on to Windows, whose drivers made the sound. DOS had no such layer, so the DOS version of AIL brought its own drivers, which played the notes on the sound card's FM chip with instruments from the timbre libraries that came with the game. OpenMiles plays music through a SoundFont synthesizer, and we found no FM synthesis or timbre library support in its documentation.
- **Other platforms.** OpenMiles is made and documented for 32-bit Windows (natively or under Wine). A game port that should also run natively on Linux and macOS needs a library that does.

## Modules

| Module | What it replaces in AIL 3 | What it does |
|---|---|---|
| `mixer` | `AIL_allocate_sample_handle`, `AIL_start_sample`, `AIL_stop_sample`, `AIL_end_sample`, `AIL_set_sample_address`, `AIL_set_sample_loop_count`, `AIL_set_sample_volume`, `AIL_set_sample_pan`, `AIL_register_EOS_callback`, `AIL_set_digital_master_volume`, the streamed sample | sample handles with address, rate, volume, pan, loop count and position, linear resampling, a stereo 16-bit software mixer, a stream over a caller-owned ring buffer. Samples are 8-bit unsigned mono PCM; a stream may also be stereo |
| `xmidi` | `AIL_init_sequence`, `AIL_start_sequence`, `AIL_branch_index`, `AIL_register_trigger_callback`, `AIL_set_sequence_volume`, `AIL_set_XMIDI_master_volume` | XMIDI parsing, delays, note durations, FOR/NEXT loops, branch points (RBRN), triggers, volume fades; sends plain MIDI events to a sink |
| `opl` | the FM chip of the AdLib and Sound Blaster cards | the OPL2/OPL3 chip, emulated by Nuked OPL3: write registers, get stereo audio |
| `fm` | the `.MDI` drivers for the AdLib and Sound Blaster cards | reads a Miles Global Timbre Library (`.AD`, `.OPL`), programs the chip per note (instrument, velocity, volume and expression, pan on the OPL3, pitch bend, sustain pedal), allocates the chip's voices (stealing the oldest), percussion by key on channel 10 |
| `music` | the glue every application would write | the sequencer, the FM driver and an optional recorder connected, and `Music.render`, which runs the sequencer on the audio clock while it adds the FM audio to a buffer |
| `smf` | | a recorder that writes the MIDI events a sequencer sends as a standard MIDI file |

## Using it from Zig

Add the package to your `build.zig.zon`. For a checkout next to your project:

```zig
.dependencies = .{
    .openail3 = .{ .path = "../OpenAIL3" },
},
```

A path dependency is used as it is on disk, so an edit in the library is in your next build. Then import the module in your `build.zig`:

```zig
const openail3 = b.dependency("openail3", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("openail3", openail3.module("openail3"));
```

And use it:

```zig
const openail3 = @import("openail3");

var mixer = openail3.Mixer.init(44100);
const sample = mixer.allocateSample() orelse return error.NoHandle;
mixer.setAddress(sample, sample_bytes);                           // 8-bit unsigned mono PCM you own
mixer.setPlaybackRate(sample, 11025);
mixer.setPan(sample, 32);                                         // 0 = left, 127 = right
mixer.start(sample);

// music: the sequencer and the FM driver, connected (bank = the game's .AD or .OPL file)
const music = try openail3.Music.create(gpa, .{ .sample_rate = 44100, .bank = bank_bytes });
_ = music.seq.load(0, xmi_file_bytes);
music.seq.start(0);
music.seq.branch(0, 3);                                           // AIL_branch_index

// in your audio callback or pump
mixer.mix(out_i16_stereo);                                        // the samples
music.render(out_i16_stereo);                                     // adds the music, the sequencer follows the audio clock
```

`Music.render` advances the sequencer with the samples being made, so the notes do not depend on how often the application's own loop runs. To drive the sequencer from your own clock instead (a game clock, or for rendering a file), call `music.update(now_seconds)` and `music.mixInto(out)`; do not mix the two ways on one `Music`. Without a `bank` there is no FM driver, but the sequencer still runs; `.record = true` collects the events for `music.midiFile()`. To use the sequencer alone with your own MIDI output, create a `openail3.Sequencer` with your sink and call `update`.

The library has no locks: the calls must not run concurrently with `mix` or `render`, so serialize them in the application. Which sound gets a sample handle when all are playing is also the application's decision, as with Miles. `Sequencer.trace` is an optional callback that reports what happens, for debugging.

## Building and testing

OpenAIL3 needs Zig 0.17.

```
zig build
zig build test
```

One test checks a game's own timbre library, which this repository cannot include. It is skipped unless the environment variable `OPENAIL3_TEST_BANK` names an `.AD` or `.OPL` file.

## How complete it is

"Done" means that it works for what Z needs; it does not mean that it was compared with Miles in every case. In particular, the sound has not been compared sample for sample with the output of the original drivers.

### Digital sound

| Feature | State | Notes |
|---|---|---|
| 8-bit mono samples, volume, pan, loop counts, master volume | Done | linear resampling and a linear pan law |
| Sample handles: allocate, release, init, start, stop, resume, end, status, position | Done | a fixed number of them (`mixer.N_SAMPLES`) |
| Streaming from a double buffer | Partial | one stream, 8-bit, mono or stereo, read from a ring buffer the caller fills |
| 16-bit and stereo samples | Missing | |
| Changing a playing sample's rate, volume, pan | Done | |
| End-of-sample callback | Done | |
| Buffer callbacks | Missing | |
| File streaming (`AIL_open_stream`), ADPCM | Missing | |

### XMIDI music

| Feature | State | Notes |
|---|---|---|
| Notes with durations, delays, FOR/NEXT loops, branch points | Done | |
| Start, stop, sequence volume, XMIDI master volume | Done | up to a fixed number of sequences (`xmidi.N_SEQ`) |
| Fading out | Partial | to silence only |
| Triggers (controller 119) | Done | calls your callback, which may branch |
| Pause and resume, tempo changes, sequence loop count, position queries | Missing | |
| Beat, bar, prefix and end-of-sequence callbacks | Missing | |
| Files with several tunes | Missing | only the first is played |
| Channel lock, voice protect, bank change, beat counter controllers | Missing | dropped |

### Sound hardware

| Feature | State | Notes |
|---|---|---|
| OPL2 and OPL3 chip | Done | Nuked OPL3 |
| FM driver: two-operator timbres, percussion, volume, expression, pan, pitch bend, sustain | Partial | the bend range is fixed at two semitones; a note beyond the chip's voices takes the oldest one |
| Four-operator timbres, modulation wheel, channel pressure | Missing | |
| General MIDI output | Missing | the sequencer hands plain MIDI events to your sink, and `smf` writes them to a file; there is no soundfont synthesizer and no MIDI port output |
| The `.DIG` and `.MDI` driver files | Not used | the mixer and `fm` take their place |

### The rest of AIL

There are no `AIL_*` functions for C programs, so existing code that calls AIL has to be adapted. Also missing: the startup and driver installation functions, preferences, timers (`AIL_register_timer`), recording, CD audio, DLS and 3D audio.

## Licenses

OpenAIL3's own code is under the MIT license (`LICENSE`).

`vendor/nuked-opl3` is Nuked OPL3 by Nuke.YKT, which stays under the GNU Lesser General Public License, version 2.1 or later. The LGPL covers that library and changes to it, not the code that merely uses it, so OpenAIL3's own code can be MIT and a program that includes it can have a license of its own. What does apply to anyone who distributes such a program, because Nuked OPL3 is linked into it statically: keep the notice and ship the LGPL's text, publish any changes made to Nuked OPL3, and give the recipients what they need to rebuild the program with a modified Nuked OPL3 (its source code or object files). A program whose source is public meets the last point by that. See `vendor/nuked-opl3/README-openail3.md`.
