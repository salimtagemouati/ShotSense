# CleanShot X workflow parity

ShotSense 0.5.0, staging build 9. The comparison uses the supplied CleanShot X settings and the audited local workflows. [CleanShot screenshots](https://cleanshot.com/screenshots) · [Open-source reference audit](reports/OPEN_SOURCE_REFERENCE_AUDIT.md) · [0.5 verification](reports/STILL_CAPTURE_ANNOTATE_RESULTS.md)

| Workflow | ShotSense 0.5 |
|---|---|
| Area, display, window and self-timer | ScreenCaptureKit stills at native resolution, with area and window selection, a 3/5/10-second timer and cancellation. macOS capture consent is required for a real capture. |
| Capture Area & Copy | A capture command and optional global shortcut. PNG reaches the clipboard before the one normal library publication. |
| Capture Previous Area | A capture command and optional global shortcut. The last successful area is remembered for the session. Display identity, frame, scale and rotation are checked before reuse. An incompatible selection offers reselection. |
| Multiple physical displays and fullscreen Spaces | Coordinate and display-change tests cover mixed-scale inputs and incompatible layouts. Physical mixed-display, unplug and fullscreen Space behavior still need acceptance. |
| Quick Access | Floating thumbnail with Copy, Save, Annotate, Pin and drag-out, configurable placement and dismissal, and one restorable preview. Stacked previews remain outside this release. |
| Annotation | Non-destructive crop, seven mark tools including numbered steps, canvas and list selection, move, resize, property editing and deletion. Crop, marks and background share undo/redo. Edited documents stay in memory while open. |
| Image export | Copy, Save and Drag render the same frozen revision as an opaque-redaction-safe, flattened PNG. The original is protected against replacement. The drag starts with an icon and provides the PNG through native pasteboard and file-promise APIs. |
| Screenshot history | Searchable local library, OCR, naming and five recent captures in the capture menu. Older screenshots can be previewed from their verified current file. |
| Pinning | Resizable floating windows with opacity, Copy and Save. Pinning the same indexed capture reuses its window within the session. |
| Shortcuts | Five optional capture bindings in Settings. Existing bindings are retained. New bindings default to Off. |
| Text recognition | Indexed text can be copied with or without line breaks. On-demand recognition from an unsaved capture remains outside this milestone. |
| Scrolling capture, recording and video editing | Outside ShotSense 0.5. |

Artwork and implementation are original to ShotSense. BetterShot and Snapzy informed the interaction design. [BetterShot editor reference](https://github.com/KartikLabhshetwar/better-shot/blob/0e005e9ce4bcf0c35f6672367e659039bbb85f90/Sources/BetterShot/AnnoEditorInteraction.swift) · [Snapzy drag reference](https://github.com/andynvt/snapzy/blob/dec0e794503c3595ee2fe3462aafe5effa70f966/Snapzy/Features/Annotate/Components/AnnotateDragHandleView.swift)
