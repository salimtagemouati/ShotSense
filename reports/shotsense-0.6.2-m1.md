# Milestone 1 · Stable base

## Changes and evidence

- Reproduced two running copies under `local.shotsense.library.staging`, both launched through LaunchServices (parent PID 1). PID 35958 was the installed 0.6.1 build 11 at `~/Applications/ShotSense.app`. PID 36746 was an older 0.4.0 build 8 in the October Codex output directory. The login job points only to the installed path. An old isolated watcher and its helper were also orphaned. Requested an orderly quit for 0.4.0, stopped that isolated watcher, and observed only the installed process afterward.
- Staged builds take an exclusive per-user, per-bundle-ID lock before SwiftUI launches. A later copy hands off to the running app. The current delegate also asks older copies sharing its bundle ID to quit normally.
- The library now enumerates live PNGs, validates indexed paths and signatures, and displays a filename-based row for a file awaiting reconciliation. No history rows are removed. It refreshes after directory changes. The signed CLI returned 39 visible PNGs against 39 on disk at the test snapshot.
- The capture frame records a UUID and the foreground app at capture start, or the verified owner of a selected window. The organizer consumes the bounded file metadata in its existing decision trace. The provisioned update patches just the installed organizer’s capture intake. It has no schema change.
- Fixed the Settings header sizing and gave the form its own available height for scrolling.

## Flagged for review

The seven 20:06–20:08 Finder/WhatsApp captures from the supplied Golden Gate reference run are possible test fixtures. They have distinct SHA-256 hashes and may show different overlays, so visual similarity is insufficient to call them duplicates. They are listed here for review and were kept.

- `2026-11-25_2006_WhatsApp_cloudy-h-l.png`, `2026-11-25_2006_WhatsApp_cloudy-h-l_2.png`, `2026-11-25_2006_WhatsApp_file-edit-chat-call-view.png`
- `2026-11-25_2007_Finder_cloudy-h-l.png`, `2026-11-25_2007_WhatsApp_cloudy-auto-scro.png`, `2026-11-25_2007_WhatsApp_h-l.png`
- `2026-11-25_2008_Finder_cloudy-h-l.png`

## Tests and rollback

163 Python tests passed (the existing 162 and one live-library regression). Native capture, shortcut, lifecycle, and instance tests passed. The real fixture watcher verified one rename per capture, valid capture IDs, the explicit app source, Finder tags, and unchanged PNG bytes. The signed candidate passed nested signature checks. Launching its executable with the installed copy running left just the installed copy. Actual login, wake, and the installed organizer upgrade remain unverified. The staged app has not been substituted for the installed app.

A verified app backup, organizer runtime, and SQLite online snapshot are in `build/0.6.2-m1/baseline-backup`. The rollback below restores code and preserves the live database and any captures made after the backup.

```sh
python3 "$HOME/Developer/ShotSense/scripts/daily_release.py" rollback "$HOME/Developer/ShotSense/build/0.6.2-m1/baseline-backup"
```
