# Milestone 2 · Quick Access

The baseline advertised a file promise and PNG pixels, with no real file URL. Its thumbnail press also called `makeKey()`, which could change window focus. The baseline harness exercised the promise and raw image bytes, so its passing result did not cover these failures.

The staged app prepares a private, immutable PNG copy before presenting the thumbnail. One drag item advertises its stable file URL, PNG bytes, and a Finder-compatible file promise. A real URL therefore survives organizer renames, and clipboard-only captures can be dragged without a library file. Pressing a thumbnail holds the overlay timer without making its panel key. The timer, swipe handler, and frame changes yield to a press or active drag.

Quick Access stacks up to three rounded thumbnails with the newest at the top. On hover it reveals a dark scrim, a horizontal Copy/Save row, and compact actions. Entry and dismissal fade over 140 ms and respect Reduce Motion.

| CleanShot reference | ShotSense rendered fixture |
| --- | --- |
| [Stack](/Users/salim/Developer/ShotSense/reports/cleanshot-reference-images/quick-access-stack.png) | [Stack](/Users/salim/Developer/ShotSense/build/0.6.2-m2/QA/shotsense-overlay-idle.png) |
| [Hover](/Users/salim/Developer/ShotSense/reports/cleanshot-reference-images/quick-access-hover.png) | [Hover](/Users/salim/Developer/ShotSense/build/0.6.2-m2/QA/shotsense-overlay-hover.png) |

ShotSense uses a smaller corner inset, tighter corners, a bottom action row, and original icon placement and color. CleanShot timing and the remaining hover states could not be observed live. [Reference notes](cleanshot-reference.md)

## Tests and rollback

163 Python tests, native capture and shortcut harnesses, the overlay harness, and the signed package checks passed. The AppKit fixture verified three cards, first-press routing, timer hold, and a non-key panel. The pasteboard fixture verified stable URL and PNG bytes across a source rename and exclusive Finder-promise writes. The Settings render confirms its title remains on one line.

ChatGPT, claude.ai in Brave, WhatsApp, Notion, and Finder/Desktop all remain **unverified** for physical drag input and the five-drop count. The harness results establish the representations and input handoff inside ShotSense. They do not establish external-app acceptance.

The installed 0.6.1 build remains in use. The previous staged build remains at `build/0.6.2-m1/ShotSense.app`. The baseline backup for this milestone is in `build/0.6.2-m2/baseline-backup`.

```sh
python3 "$HOME/Developer/ShotSense/scripts/daily_release.py" rollback "$HOME/Developer/ShotSense/build/0.6.2-m2/baseline-backup"
```
