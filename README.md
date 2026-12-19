# MPC parameter locks (Step Lock)

Hold a step button, turn a Q-Link, and that value is locked to that step only. The next step goes back
to the sound you had before. This is the "parameter lock" workflow known from Elektron machines, on an
Akai MPC, from any screen. You don't need to switch to the Step Sequencer's automation mode.

Step Lock is an MPC controller script (Lua) plus a small native helper library. It writes MPC's own
automation events into the clip, so the locks play back, save, load and export like automation you
made by hand.

> **Status: experimental.** Tested on an MPC Live III with MPC OS 3.11 only. It works for plugin tracks:
> heard working on JN-106 with the current version, and on Mono-101 with an earlier version. Expect rough edges, and keep backups of projects you care about.

## How to use it

1. Select a plugin track and a clip.
2. Hold a step button (1–16).
3. Turn any Q-Link that controls a plugin parameter.
4. Keep holding the step for about half a second after you stop turning. The lock is written then.
5. Let go. Play the clip: the parameter jumps to the locked value on that step and back on the next.

More:

- **Several steps at once:** hold more than one step while you turn, and each held step gets the lock.
- **Several parameters on one step:** turn more than one Q-Link while holding the step.
- **Change a lock:** hold the step again and turn the same Q-Link.
- **Clear the locks on this track and clip:** hold steps 15 and 16 together for 2 seconds.
- **While playing:** locking works while the sequencer runs. Knob movement caused by playback of
  existing locks is recognised and ignored.

## Install

You need an MPC running MPC OS 3.11 with **Preferences > Unverified Controller Scripts** switched on.

1. Get the files:
   - `script/stepLock.lua` and `script/stepLock.ini` from this repo,
   - `steplock_native_2.so`: build it with `native/build.sh` (needs Docker with arm64 emulation).
     A prebuilt copy will be attached to releases.
2. Copy all three into a new folder `MPC Documents/Devices/Step Lock/` on the MPC's drive.
3. Switch **Unverified Controller Scripts** off and on again so MPC loads the script.

The `.ini` names the Live III's DIN-B MIDI port. Nothing is mapped on it; MPC only calls a script's start-up
code on a rescan if the script has a port. On another model, put a port that model has in `input=` and `output=`.

## How it works

- **Seeing what you do.** The script polls the step buttons
  (`mpc.controlSurface.stepSequencer.IsPressed`) and listens to every Q-Link's value. When a Q-Link moves
  while a step is held, it remembers the step, the Q-Link's target name and the new value.
- **Finding the parameter.** MPC needs an automation number for the parameter, and the Lua API doesn't
  provide it. However, MPC stores each plugin track's Q-Link layout, with every parameter's name and
  automation number, inside the track. So the script:
  1. saves the current track to `/tmp` with `mpc.project.SaveTrack`;
  2. calls the helper library (loaded with Lua's `package.loadlib`), which unpacks MPC's compressed
     track file into a plain Lua file. This is needed because MPC 3.11 scripts can't read files themselves;
  3. loads that file with `loadfile` and looks up the Q-Link's name in the table.

  This happens when you change track, takes about 0.2 s, and works for any plugin with no parameter lists.
  The helper uses no Lua internals at all (fixed file paths, no arguments, no return values), so it
  doesn't depend on how MPC builds its Lua.
- **Writing the lock.** A lock is MPC's own pattern of program-automation events:
  - the locked value at the start of the step;
  - the previous value at the start of the next step;
  - the previous value at time 0, so the clip starts from the right sound.

  The automation id is 4096 plus the parameter's automation number.
- **Editing safely.** MPC treats two events for the same parameter at the same time as one event. So the
  script never rewrites everything: it deletes events it no longer needs, changes values in place and adds
  only new ones.

## Features

- Parameter locks from any screen, with the step buttons and Q-Links.
- Any plugin: the parameter table is read from the track, not from a built-in list.
- Several steps and several parameters per lock gesture.
- Locking while the sequencer plays.
- Locks are ordinary MPC automation: they save with the project and show in MPC's own editors.

## Limitations

- **Bar 1 only.** Locks go into the first bar of the clip. The script can't see which step-sequencer
  page you're on.
- **4/4, 16 steps of a 16th note each** (240 pulses at 960 PPQ).
- **Plugin tracks only.** Drum and keygroup program parameters, track volume, pan and sends aren't supported.
- **The lock list lives in memory.** After a script or project reload, existing locks still play, but the
  script no longer knows about them: you can't change or clear them with Step Lock until it can read them
  back (see the roadmap).
- **No single-lock delete yet.** You can change a lock or clear all of them.
- **Recorded automation:** if the parameter already has automation in the clip, a lock edits around it but
  doesn't understand it.
- **Depends on `package.loadlib`.** If a future MPC OS update stops scripts from loading native libraries,
  the parameter lookup stops working.
- **MPC OS 3.11, Live III only so far.** The Force and other models are untested. The Force needs a 32-bit
  build of the helper.
- MPC writes `/tmp/steplock-track.xtk` and the helper writes `/tmp/steplock-track.lua` each time a track is read.

## Roadmap

1. **Read existing locks back from the saved track** (the saved track also holds the clip's events). Locks
   then survive reloads and the script handles automation MPC recorded itself.
2. **Delete a single lock:** hold the step and turn the Q-Link back to the unlocked value.
3. **Bars and pages:** lock on the step-sequencer page you're looking at, using the clip length and time
   signature from the saved track.
4. **Drum and keygroup programs:** use MPC's per-note values (tune, filter, envelope, level, pan…) where they fit.
5. **Packaging:** prebuilt helper on releases, one folder to copy, versioned updates.
6. **Force** and other MPC models.

## Repository layout

- `script/`: the controller script (`stepLock.lua`, `stepLock.ini`).
- `native/`: the helper library source (`steplock_native.c`) and `build.sh`.
- `exports/`: pattern exports used to check what MPC stores.
- `docs/HANDOFF.md`: development notes: state, findings about MPC 3.11 scripting, next steps.
