# ShotSense 0.5 Still Capture and Annotate

November 25, 2026. Release 0.5.0, build 9, for Apple Silicon and macOS 27.0 or later. Physical checks ran on macOS 27.2 on one 1470 × 956 logical-pixel Retina display.

## Staging and rollback

[Signed staging app](../build/0.5-staging/ShotSense.app) · [Staging ZIP](../build/0.5-staging/ShotSense-0.5.0-build9-staging.zip) · [Signed 0.4 rollback ZIP](../build/rollbacks/ShotSense-0.4.0-build8-apple-ae9817ba.zip)

The staging ZIP unpacked and passed strict signature verification. SHA-256 is `056322d228824da8b2b369ee34bbce4bc5064addb2321b77f200a3521304d684`. The staging build retains bundle ID `local.shotsense.library.staging` and Apple Development Team ID `497VKRWC9S`. The bundle includes its organizer, Python runtime and native helper. The outer executable and screenshot helper target macOS 27.0. The package audit verified deep and per-binary signatures for 58 Mach-O files and checked linked library and runtime search paths. The final bundled organizer read five indexed synthetic captures. The code and harness revision packaged for this milestone is `70923af`. [Package inspection harness](../tests/readiness_package.py)

Quit any running ShotSense staging copy before opening the 0.5 bundle. To roll back, quit 0.5 and reopen the earlier signed bundle or extract the rollback ZIP into a separate directory. The rollback ZIP retained SHA-256 `61e4326a8d1aa7814870271cad5bc400f9e8e37df71b0c58ddd2ab8dd0ffc0a7`. The 0.4 and stabilization archives were also preserved. GUI tests used separately identified signed apps and synthetic content.

The local Git baseline was `b69e0bf`. It includes the Settings and shortcut work already present when this milestone began. The baseline passed 162 Python tests and the native annotation, overlay, capture and product harnesses. The branch is `codex/shotsense-0.5`. Private images, databases, generated builds, logs and runtime credentials are excluded. [Ignore rules](../.gitignore)

## Editor and capture

| Before | After | Why |
|---|---|---|
| Editor creates marks on a fitted image. | Select and Crop sit beside the mark tools. Canvas handles stay sized in view points and show the active mark, including separate arrow endpoints. | Moving, resizing and cropping use the same source-image coordinate system as the export. |
| Each mark can be removed from the list. | List and canvas selection share the same inspector. Color, stroke width, text, step number and size are editable where applicable. The canvas supports arrow-key nudges, Shift-arrow, Delete and Escape. | Repeated intermediate pointer updates stay in a draft. Mouse-up records one undoable edit. |
| Drag preparation flattens and encodes PNG on the main thread. | Drag starts with an icon. One serial render queue processes immutable revisions for Copy, Save and Drag. | Editing after drag start cannot change its pixels. The native file promise and promised PNG request share the frozen result. |
| Repeat capture checks display ID, frame and scale. | It also checks display UUID and rotation. Invalid geometry offers a new selection. | Failed validation cannot silently capture a different region. |

The renderer crops and clips in original pixel space and applies redactions last with solid black, integer-expanded bounds. The clipboard action receives the encoded capture before publishing it once to the existing watched directory. The organizer and journal implementation are unchanged by this milestone. [BetterShot pointer interaction](https://github.com/KartikLabhshetwar/better-shot/blob/0e005e9ce4bcf0c35f6672367e659039bbb85f90/Sources/BetterShot/AnnoEditorInteraction.swift) · [Snapzy drag reference](https://github.com/andynvt/snapzy/blob/dec0e794503c3595ee2fe3462aafe5effa70f966/Snapzy/Features/Annotate/Components/AnnotateDragHandleView.swift)

## Rendered interface

[Actual WindowServer capture of the signed editor sheet](../build/0.5-staging/QA/annotation-live.png) · [Signed QA canvas with selected mark and numbered steps, dark](../build/0.5-staging/QA/annotation-selection-dark.png) · [Signed QA crop result, light](../build/0.5-staging/QA/annotation-crop-light.png)

The editor sheet was observed at 840 × 668 points, and the standalone fixture was rendered at 1080 × 725 points in both appearances. The standalone PNGs come from the AppKit content-view cache, which can represent window chrome and compositing differently from the actual display. The WindowServer capture shows the live controls.

## Regression tests

| Check | Coverage |
|---|---|
| Python regression suite | 162 passed. |
| Native annotation | Source-to-view transforms at 1× and 2× with crop and padding, mark movement and resizing, undo/redo, pixel orientation, opaque redaction and PNG round-trip. |
| Native export | Promised PNG registration and provider data, file-promise delegate writing, fresh clipboard bytes on a private pasteboard, frozen crop/redaction, overlapping revisions, cancellation and unchanged original SHA-256. |
| Native capture and watcher | Valid and invalid previous-area geometry, display UUID and rotation, injected permission denial, cancellation before clipboard and file writes, immediate clipboard delivery, one publication and one journaled rename per capture, search and original byte preservation. |
| Native overlay, product, shortcuts, lifecycle and snapshot | Overlay placement and lifetime, drag data, capture metadata, original and new shortcut dispatch, quit/export overlap and rename-safe immutable images. |
| Signed editor UI | Actual AppKit canvas over synthetic images in dark and light. Direct pointer events exercised selection, movement, resizing, steps, crop, cancellation, keyboard nudges and delete, undo and redo. The fixture also verified actual preview and pin window visibility, including suspend and restore. |

## Drag performance

Three runs per image and revision on Apple M5. The same deterministic high-entropy images and opaque redaction were used in both optimized builds. Main-thread preparation includes the drag item and icon creation. It ends before `beginDraggingSession` and excludes WindowServer and recipient app time. PNG-ready includes the encoding worker. A pasteboard consumer that requests PNG immediately can wait for the encode via AppKit's synchronous promised-data callback.

| Synthetic fixture | Baseline main-thread median | 0.5 main-thread median | 0.5 PNG-ready median |
|---|---:|---:|---:|
| 3840 × 2160 | 520.67 ms | 0.58 ms | 526.76 ms |
| 8000 × 5000 | 2525.06 ms | 0.09 ms | 2578.87 ms |

The first 4K item in the new process took 43.55 ms to prepare, including first-use AppKit/icon work. The worker checks queue affinity before doing any full-image rendering or encoding. The 40 MP PNG was approximately 139 MB. [Comparable benchmark harness](../tests/native_editor_export.py)

## Peekaboo pilot

The pinned source `cd4b64318a0944c3e14f6e952b5c1f1e99fba714` built in a scratch checkout with its pinned Git submodules. The CLI directory had no committed `Package.resolved` at that revision, so SwiftPM resolved its transitive dependencies in the scratch tree. The executable reported 4.9.10. Commands used local in-process mode and the separate signed QA bundle ID. Existing local Accessibility, screen recording and input synthesis permissions were reported as granted. The pilot added no permissions or runtime components to ShotSense. [Pinned CLI manifest](https://github.com/openclaw/Peekaboo/blob/cd4b64318a0944c3e14f6e952b5c1f1e99fba714/Apps/CLI/Package.swift)

The pilot resolved the QA library and confirmed that Annotate opened the editor, choosing Rectangle and Add at Center produced a mark in the list, and selecting that mark exposed its editing controls. The targeted WindowServer capture verified the signed sheet visually. The status item lookup returned `MENU_ITEM_NOT_FOUND` without dispatch. A later capture-toolbar action produced a stale receipt while the menu changed. The Finder trial identified the dedicated folder window. Foreground delivery could not be verified, and the scratch folder contained no exported file. The native harness remains the regression gate. File-promise delegate coverage does not establish a physical Finder drop or PNG-only external drag compatibility.

## Remaining acceptance

Mixed-scale displays, a physical unplug, fullscreen Spaces, VoiceOver and permission revocation remain unverified. Automated denial and identity-change tests simulate those error inputs. A physical ScreenCaptureKit test from a newly identified QA app requires enabling that app in **System Settings → Privacy & Security → Screen & System Audio Recording** when it lacks an existing grant. Editable project reopen remains outside the milestone.

External file edits, stale OCR and the organizer's filesystem safety findings remain independent correctness work. The still editor has no dependency on those changes. [Prior correctness review](AUDIT_REVIEW.md)
