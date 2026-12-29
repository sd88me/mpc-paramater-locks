# MPC parameter locks (Step Lock)

![Step Lock: hold a step, turn a Q-Link, and that step keeps the value](https://raw.githubusercontent.com/sd88me/mpc-paramater-locks/main/docs/img/steplock.png)

Hold a step button, turn a Q-Link, and that value is locked to that step only. The next step goes back
to the sound you had before. This is the "parameter lock" workflow known from Elektron machines, on an
Akai MPC, from any screen. You don't need to switch to the Step Sequencer's automation mode.

Step Lock is an MPC controller script (Lua) plus a small native helper library. It writes MPC's own
automation events into the clip, so the locks play back, save, load and export like automation you
made by hand.

> **Status: MPC Live III and Akai Force.** Tested on both with MPC OS 3.11, on plugin tracks. The script and helper are
> built to work on other MPC OS 3.11 standalone models with step buttons too, but none of those has been tried yet:
> please report what you find. Keep backups of projects you care about.

## How to use it

1. Select a plugin track and a clip.
2. Hold a step button (1–16). On the Force, press Step Seq and hold a step pad (see below).
3. Turn any Q-Link that controls a plugin parameter.
4. Keep holding the step for about half a second after you stop turning. The lock is written then.
5. Let go. Play the clip: the parameter jumps to the locked value on that step.

**How long a lock lasts** works like Elektron parameter locks: the locked value holds until the next step that has
a note (or another lock), not just for one 16th. A long note keeps its locked sound to the end, and a lock on a
step without a note changes whatever is still sounding, until the next note. After the last note of the clip it
holds until the clip loops. To make every lock last exactly one step instead, set `HOLD_UNTIL_NEXT_NOTE = false`
at the top of `stepLock.lua`. If you add or remove notes later, the script moves the end of its locks to match.

More:

- **Several steps at once:** hold more than one step while you turn, and each held step gets the lock.
- **Several parameters on one step:** turn more than one Q-Link while holding the step.
- **Change a lock:** hold the step again and turn the same Q-Link.
- **Remove one lock** (sequencer stopped): hold the step and turn the Q-Link back to the unlocked value
  (within 2%). The knob must move a little, so nudge it one click past the normal value.
- **Clear the locks on this track and clip:** hold steps 15 and 16 together for 2 seconds.
- **While playing:** locking works while the sequencer runs. Knob movement caused by playback of
  existing locks is recognised and ignored.
- **The first lock on a track** takes about a second longer, and MPC briefly shows its "Progress" box: the script
  saves the track to read its parameter table (see "How it works"). You can let go of the step and carry on; the
  lock is written when the read is done. Stay on the track until then. Selecting tracks and entering notes never
  shows the box.

### On the Force

- Use a step mode where the top four rows are the steps: **Drum**, **Melodic** or one of the **8x4** modes. That gives you
  32 steps. Don't lock in **Lanes** mode: its rows are notes, so a lock can land on the wrong step.
- Holding a step pad adds a note to an empty step, as usual. If the step already has a note, MPC removes it when you
  press the pad; as soon as you turn a Q-Link, Step Lock puts it back.
- In Launch and Note mode, holding a pad and turning a Q-Link makes no lock.

## Install

You need MPC OS 3.11 standalone hardware with **Preferences > Unverified Controller Scripts** switched on.

1. Download the zip for your device from the [releases page](https://github.com/sd88me/mpc-paramater-locks/releases):
   - **Akai Force:** `StepLock-<version>-mpc-armv7.zip`
   - **MPC Live III:** `StepLock-<version>-mpc-aarch64.zip`
2. Unzip it. Copy only the inner `StepLock` folder into `MPC Documents/Devices/` on the MPC's drive, or
   `Force Documents/Devices/` on a Force. If you're updating, delete the old `StepLock` folder first.
3. Restart the device.

To uninstall, delete the `StepLock` folder and restart. If you have SSH access, `install.sh` and `uninstall.sh` in the
zip do all of this for you (see `INSTALL.md`). If a Force also has an `MPC Documents` folder, the installer asks which
one to use: run `sh install.sh -t "/sdcard/Force Documents/Devices"`.

**Updating from 0.1.0:** delete the old `Step Lock` folder (with a space) from `MPC Documents/Devices/`, or the script
will be installed twice.

To build the helper library yourself, run `native/build.sh` (needs Docker with ARM emulation) and put both `.so` files
next to `stepLock.lua` and `stepLock.ini`.

As shipped, the `.ini` names no MIDI port, so MPC starts the script when MPC starts. If you add a port your
MPC has to `input=` and `output=` (an unused one; nothing is mapped on it), switching **Unverified Controller
Scripts** off and on also restarts the script, which is handy while trying versions.

## How it works

- **Seeing what you do.** The script polls the step buttons
  (`mpc.controlSurface.stepSequencer.IsPressed`; on the Force the pads, `mpc.force.pads.IsPressed`) and listens to every Q-Link's value. When a Q-Link moves
  while a step is held, it remembers the step, the Q-Link's target name and the new value.
  Asking about one step button or pad holds up MPC's screen for about 3 ms. So all of them are asked about only after the
  clip has changed (a step press often adds or removes a note) and when a Q-Link starts to move; in between only the held
  ones are, plus two others in turn on an MPC, where a press counts even if it doesn't change the clip.
- **Finding the parameter.** MPC needs an automation number for the parameter, and the Lua API doesn't
  provide it. However, MPC stores each plugin track's Q-Link layout, with every parameter's name and
  automation number, inside the track. So the script:
  1. saves the current track to `/tmp` with `mpc.project.SaveTrack`;
  2. calls the helper library (loaded with Lua's `package.loadlib`), which unpacks MPC's compressed
     track file into a plain Lua file. This is needed because MPC 3.11 scripts can't read files themselves;
  3. loads that file with `loadfile` and looks up the Q-Link's name in the table.

  This happens when you turn a Q-Link with a step held on a track it hasn't read yet, or whose clip changed since,
  and works for any plugin with no parameter lists. Knob turns made during the read are kept and written after it. The same file holds the clip's events, so the script also reads the locks
  already in the clip: locks survive script and project reloads.
  The helper uses no Lua internals at all (fixed file paths, no arguments, no return values), so it
  doesn't depend on how MPC builds its Lua.
- **Writing the lock.** A lock is MPC's own pattern of program-automation events:
  - the locked value at the start of the step;
  - the previous value at the start of the next step with a note (or the next step, in one-step mode);
  - the previous value at time 0, so the clip starts from the right sound.

  The automation id is 4096 plus the parameter's automation number.
- **Editing safely.** MPC treats two events for the same parameter at the same time as one event. So the
  script never rewrites everything: it deletes events it no longer needs, changes values in place and adds
  only new ones.

## Features

- Parameter locks from any screen, with the step buttons and Q-Links; on the Force with the step pads (32 steps).
- Any plugin: the parameter table is read from the track, not from a built-in list.
- Several steps and several parameters per lock gesture.
- A lock holds until the next step that has a note or a lock, like the Elektron lock (one step only is a setting).
- Locking while the sequencer plays.
- Locks you made earlier are read back from the clip, so you can change or remove them after reloading
  the project or the script. Turn a locked knob back to its normal value to remove that one lock;
  hold steps 15 and 16 for 2 seconds to remove every lock Step Lock made on the clip.
- Locks follow MPC's step size, triplets included: at 1/8 the 16 steps cover two bars.
- The track is saved only when it has to be: at the first lock on a track, and at the first lock after its clip
  changed in another way than by holding steps (you recorded or edited notes, for example).
- Notes you add by holding a step need no new save, and earlier locks end at the new note.
- If holding a step removes its note, the note comes back when you turn a Q-Link.
- A burst of Q-Link changes at once (MPC re-sending its values after a plugin swap or a save) is ignored,
  so it can't write locks you never made.
- Locks are ordinary MPC automation: they save with the project and show in MPC's own editors.

## Limitations

- **First page only.** Locks go to the first 16 steps (32 on the Force) of the clip, at whatever step size MPC's time division is
  set to (at 1/8 that is two bars). The script can't see which step-sequencer page you're on.
- **Plugin tracks only.** Drum and keygroup program parameters, track volume, pan and sends aren't supported.
- **Clip workflow only:** the track needs a clip in the selected slot. With an empty slot the script shows
  "Create or select a clip first".
- **Recorded automation is left alone:** if a parameter has automation that is not on MPC's step grid,
  Step Lock won't lock that parameter in that clip.
- **The save box** appears at the first lock on a track, and at the first lock after its clip changed in another way than
  by holding steps. A very short tap on a step can count as such a change.
- **Depends on `package.loadlib`.** If a future MPC OS update stops scripts from loading native libraries,
  the parameter lookup stops working.
- **Device testing so far (MPC Live III, MPC OS 3.11):** locks on three plugins, any-plugin parameter lookup,
  hold until the next note, a lock on a step without a note, changing a lock after reloading the script,
  removing one lock, locks at 1/8 (bar 2) and 1/16 in the same clip, adding a note and the lock's end following it,
  track memory (no second save), and clearing. The sound of the restore point at playback has not been checked by ear since the last changes.
- **Tested on the Force (MPC OS 3.11):** locks on empty steps and on steps with a note, while playing, in Launch and Note
  mode (no lock), and clearing, with one plugin. While a clip is recording, step pads make no locks.
- MPC writes `/tmp/steplock-track.xtk` and the helper writes `/tmp/steplock-track.lua` each time a track is read.

## Roadmap

1. **Erase + step to remove a lock.** Scripts can't see the Erase button, so this needs another route.
2. **Test the lock take-over and single-lock removal on more projects and plugins.**
3. **Pages:** lock on the step-sequencer page you're looking at.
4. **Drum and keygroup programs:** use MPC's per-note values (tune, filter, envelope, level, pan…) where they fit.
5. **Other models:** test on more MPCs.

## Repository layout

- `script/`: the controller script (`stepLock.lua`, `stepLock.ini`).
- `tests/`: offline tests against a pretend MPC (`lua5.4 tests/turns_test.lua`, and `tests/force_test.lua` for the Force).
- `native/`: the helper library source (`steplock_native.c`) and `build.sh` (64-bit and 32-bit ARM).
- `exports/`: pattern exports used to check what MPC stores.

## What MPC 3.11 controller scripts can and can't do

Found while building this (MPC Live III, MPC OS 3.11), in case it helps other script authors:

- On the Force a script can't tell which pad mode is on (`stepSequencer.GetCurrentMode()` always says "Drum Seq"). Pads count
  from 1 at the bottom left. In a step mode a press changes the clip's event count at once, and
  `mpc.commandManager.Undo()` takes it back.

- No `io` or `os` library. `mpc.filesystem` exists but only has `Help` (the SDK docs list `Read`/`Write`).
- `package.loadlib` works, and so does `loadfile`. A native library can bridge what Lua can't do.
- `mpc.project.SaveTrack(name, path)` writes a gzip track file **in the background**: poll until it is complete.
  Saving shows MPC's "Progress" pop-up for about 0.7 s. `mpc.ui.popups.CloseCurrentPopup()` closes it, but
  MPC reopens it straight away. Saving also makes MPC re-send every Q-Link value.
- A program-automation event is stored by its number; the name you pass to `CreateProgramAutomationEvent` is ignored.
- A clip's events can be created, changed and deleted, but not read: there is no event getter.
  `Create…Event` returns a handle; read existing events from a saved track instead.
- Two automation events for the same parameter at the same time are one event.
- Hardware buttons can be pressed by a script but not read (`Press`/`Hold`/`Release`/`DoublePress` only).
  The step buttons are the exception: `stepSequencer.IsPressed(n)`.
- Globals are shared between scripts, and a library loaded with `loadlib` stays loaded by path: give an
  updated library a new file name.

## Licence

MIT, see `LICENSE`.
