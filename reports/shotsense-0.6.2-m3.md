# Milestone 3 · Capture selection

## Changes

- The dimmed area picker displays crosshair guides, an actively sampled 17 × 17 pixel magnifier, a live pixel-dimensions badge, and selection handles. With area review enabled, drag a handle to resize or drag inside the area to move it. Space switches to a highlighted window and back. Escape cancels.
- The menu-bar menu displays active shortcut hints beside capture modes, clipboard-only commands, and recent captures. The five Carbon shortcut registrations retain their previous values.
- At the default Settings size, the title fits on one line and the shortcut form scrolls through the final row. [Scrolled Settings evidence](/Users/salim/Developer/ShotSense/build/0.6.2-m3/QA/shotsense-shortcuts-scrolled.png)

## Evidence and remaining acceptance

163 Python tests passed, including the original 162. Native capture, shortcuts, overlay, and the updated UI fixture passed. The latter checked Space, Escape, resizing, moving, scrollable Settings, and an actual ScreenCaptureKit pixel sample of a controlled on-screen window below an excluded panel. The build passed nested signature verification. [Visual comparison](shotsense-0.6.2-comparison.md)

Physical cross-app shortcut delivery, login and wake, and 5/5 real drag drops into each of ChatGPT, claude.ai in Brave, WhatsApp, Notion, and Finder/Desktop remain unverified. The supplied CleanShot references supported the interaction comparison. A live CleanShot still-area capture was unavailable.

## Staging, installation and rollback

The final signed candidate is `build/0.6.2-m3/ShotSense.app` (0.6.2, build 14). The installed 0.6.1 copy remains active. The earlier staged apps remain available.

After approval to replace the installed copy, use this command. It makes a fresh backup before replacing code and leaves the live database in place.

```sh
python3 "$HOME/Developer/ShotSense/scripts/daily_release.py" install \
  "$HOME/Developer/ShotSense/build/0.6.2-m3/ShotSense.app" \
  --backup "$HOME/Developer/ShotSense/build/0.6.2-m3/deployment-backup" --apply
```

One-command rollback from the verified baseline backup. The rollback restores the app and organizer runtime while preserving the live SQLite history and screenshots.

```sh
python3 "$HOME/Developer/ShotSense/scripts/daily_release.py" rollback "$HOME/Developer/ShotSense/build/0.6.2-m3/baseline-backup"
```
