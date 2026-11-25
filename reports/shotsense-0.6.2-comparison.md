# ShotSense 0.6.2 visual comparison

| CleanShot X supplied reference | ShotSense 0.6.2 staged fixture |
| --- | --- |
| ![CleanShot Quick Access hover](/Users/salim/Developer/ShotSense/reports/cleanshot-reference-images/quick-access-hover.png) | ![ShotSense Quick Access hover and stack](/Users/salim/Developer/ShotSense/build/0.6.2-m3/QA/shotsense-overlay-hover.png) |
| ![CleanShot full-display recording selection](/Users/salim/Developer/ShotSense/reports/cleanshot-reference-images/recording-selection.png) | ![ShotSense still-area selection with magnified pixels](/Users/salim/Developer/ShotSense/build/0.6.2-m3/QA/shotsense-selection.png) |

- Quick Access shares the corner stack and hover actions. ShotSense places Copy and Save along the bottom with its own button treatment, spacing, and accent color.
- The supplied CleanShot selection image shows recording controls. A matching CleanShot still-area image was unavailable. ShotSense’s still selector shows its own blue edge, pixel lens, dimensions badge, and guide lines.
- CleanShot live capture states and animation timings were unavailable. ShotSense images are AppKit renders from controlled fixtures. The magnifier’s live pixel reading was tested separately against an on-screen synthetic target. [Reference notes](cleanshot-reference.md)
