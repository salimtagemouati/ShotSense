# CleanShot X workflow parity

ShotSense 0.4.0, staging build 8 and the current source snapshot. The reference is the supplied CleanShot X demonstration and public screenshot workflow. This copy carries forward the archived parity notes. Source locations and the new synthetic test results are in the audit. [CleanShot screenshots](https://cleanshot.com/screenshots) · [ShotSense audit](reports/OPEN_SOURCE_REFERENCE_AUDIT.md)

| Workflow | Status | ShotSense today |
|---|---|---|
| Area, display, window and self-timer | Complete on tested display | ScreenCaptureKit stills at native scale, area selection, highlighted window selection, 3/5/10-second delay and cancellation. The normally launched app requires macOS capture consent. |
| Multiple physical displays and fullscreen Spaces | Unverified | Display-local selection, disconnection handling, per-display scaling and panel placement have code and geometry coverage. Prior physical testing used one Retina display. This audit reran synthetic geometry and publication checks. |
| Quick Access Overlay | Partial | Thumbnail, hover/focus controls, Copy, Save, Annotate, Pin, drag-out, configurable placement and dismissal. One in-memory preview can be restored. The reference also shows stacked previews. |
| Annotation and editing | Partial | Six annotation tools, deliberate opaque redaction, backgrounds, undo/redo and flattened PNG copy, save and drag. Synthetic rendering, clipping, undo/redo and source preservation passed. Crop, numbered steps, moving or resizing existing marks and editable reopen remain open. |
| Scrolling capture | Missing | The reference shows selecting a scroll region and reviewing a stitched preview. |
| Screenshot history | Partial | Local searchable library, OCR and naming, native menu with five recent thumbnails. Restoring an older library capture opens a preview from its current verified file. Three concurrent synthetic publications produced three searchable, journaled copies with preserved bytes. |
| Pinning | Implemented in source | Resizable floating panels with opacity, copy and save. Reopening the same indexed capture reuses its pin during the session. Multiple-window focus and Spaces behavior remain open for GUI verification. |
| Recording | Missing | The reference shows GIF and video recording with size and microphone controls. |
| Video editing | Missing | No video timeline or trimming in this release. |
| Export and sharing | Partial | Local PNG clipboard data, exclusive file export and native drag with a file promise. The trial also exposes direct capture-and-copy and capture-and-save shortcuts. |
| Shortcuts and automation | Partial | Three optional global capture bindings, native menu keyboard navigation and existing local organization. Global bindings start disabled. |

## Installed trial reference

The prior observed CleanShot X 5.0.2 UI on this Mac exposes **After Capture** in General preferences, with separate columns for screenshots and recordings. The visible choices include showing Quick Access and opening Annotate. This lets someone set their usual destination once and choose a different action for an individual capture.

The supplied settings screenshots show three local interactions worth distinguishing when comparing builds. The installed version was confirmed from its bundle metadata in this audit. This audit used those observations and bundle metadata without interacting with the app.

| Interaction | CleanShot X trial | ShotSense 0.4 |
|---|---|---|
| Capture an area and immediately paste it | A searchable shortcut list includes “Capture Area & Copy to Clipboard” alongside Save, Annotate and Pin variants. | Capture Area opens a preview. Copy there puts the image on the clipboard. |
| Copy text from the screen | Capture Text has separate shortcuts to preserve or remove line breaks. | The organizer recognizes text in saved images for library search. |
| Capture the same rectangle again | Capture Previous Area is a separate shortcut action. | Starting another area capture opens the selection tool again. |

**Next milestone.** Still Capture and Annotate adds crop, mark selection and adjustment, numbered steps, responsive drag-out, Capture Area & Copy and Capture Previous Area. Validate distribution identity and capture behavior on a second physical display before release. Acceptance requires a normally launched authorized fixture bundle to capture the intended window or area at native scale, retain the last preview across Spaces, recover from disconnection and produce one searchable library row per saved capture. Exercise keyboard-only restore, VoiceOver and a Finder file-promise drop in the same pass. Scrolling capture follows as a manual, fixture-tested workflow.
