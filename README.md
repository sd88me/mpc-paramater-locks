# MPC parameter locks

Hold a step on the MPC step sequencer, turn a Q-Link, and the value is locked for that step only
(like parameter locks on an Elektron machine). No Step Sequencer Automation mode needed.

Status: experimental. Works on an MPC Live III (MPC OS 3.11) for one plugin so far.

- `script/`: the MPC controller script (`stepLock.lua` + `stepLock.ini`). Install by copying both files into
  `MPC Documents/Devices/Step Lock/` and switching Preferences > Unverified Controller Scripts off and on.
- `exports/`: pattern exports used to check what MPC stores.
- `docs/HANDOFF.md`: current state, findings and next steps.
