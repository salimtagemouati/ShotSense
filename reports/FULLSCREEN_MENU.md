# Full-screen menu · 0.6.2 build 18

Build 17 could expose its menu to Accessibility while the first command was absent
from the visible Space. Clicking its expected position hit the full-screen app.
A staged attempt to attach the native popup to a transparent panel put only the
anchor on that Space.

Build 18 presents the existing capture commands in a nonactivating AppKit panel.
The status item owns its lifetime through the system's expanded-interface session.
Submenus open within the panel. The toolbar and options shortcut retain their
native popup. The five capture shortcut registrations are unchanged.

## Verification

- Automated WindowServer clicks on the signed candidate opened Capture Area in
  full-screen ChatGPT and in a regular desktop test window. Escape dismissed the
  picker and returned input to the originating app.
- The same check passed on the installed build in a disposable native full-screen
  window. The harness checks the foreground window's full-screen flag, an actual
  on-screen menu and the owner and label of the control under the pointer.
- 164 organizer tests passed. The native capture, shortcut, lifecycle and daily
  UI harnesses passed. The package check verified 59 embedded binaries.
- Physical mouse input and external displays remain unverified. Ardia reproduced
  the original failure. Its post-install check lacked a focused full-screen window.

Run the opt-in main-display check from the repository with a full-screen app
frontmost. Use the desktop argument for a regular window.

```sh
xcrun swift tests/status_menu_click.swift
```

## Rollback on the test Mac

```sh
python3 "$HOME/Developer/ShotSense/scripts/daily_release.py" rollback "$HOME/Developer/ShotSense/build/0.6.2-build18-fullscreen/installation-backup"
```
