# ShotSense specification — macOS 27.2 audit

Python 3.13 and a native arm64 Swift helper. Flat folder and one analysis worker; on-device Vision and optional Foundation Models. No HTTP screenshot upload. The separately staged SwiftUI library/menu-bar app uses the read-only presentation API; its reuse/editor actions work on immutable image copies and never mutate the organization database or original screenshots. State is retained in a 0700 folder and SQLite database with WAL, FULL synchronous and 0600 database mode.

## Configuration and naming

Required `folder`, `state_dir`, `helper`. Defaults: `grace_seconds=5`, `stable_seconds=0.75`, `ocr_timeout=150`, `model_timeout=30`, `ocr_profile=pinned`, `ocr_languages=["en-US","fr-FR"]`, `ocr_long_side=0`, `retry_seconds=[15,60,300,900]`, `app_history_seconds=300`, `foundation_models=true`, `tags=true`, `dry_run=false`. Retry at the final delay indefinitely. Other valid profiles: `current`, `cpu`, `gpu`; pinned profiles validate the configured languages against Vision at runtime.

`naming_template` defaults to `{date}_{time}_{app}_{slug}`. It must contain both date and time, may contain app/slug/category, and permits no path separators, colon, controls, hidden prefix, field traversal, conversions or format specifiers. `{date}_{time}` is a timestamp-only template. Original PNG extension case is preserved. Safe Unicode letters/numbers and diacritics survive. Basename is truncated at a UTF-8 boundary with room for collision suffixes. Field values come from capture time, observed app and redacted OCR/model evidence.

Category rules use at most adjacent OCR lines, not arbitrary text across the whole image. A distinctive visible CamelCase project title can be used without model inference. OCR must succeed before rename. Timeout/failure stays pending with the original name even in timestamp-only mode. Text-model labels are restricted to OCR words; image model runs only for under 20 non-whitespace OCR characters, and uniform blanks bypass it. Screenshot text is untrusted data, never instructions. Redaction covers common secrets, not all private content.

## Detection, reconciliation and recovery

1. Baseline all pre-existing regular files on initial install; catch up on eligible PNG captures arriving while the service was off. Ignore hidden/temp/symlink/unrelated files. Never rebaseline or rename historical screenshots on update.
2. Track app events/polls on the AppKit main thread with regular activation policy only; capture time uses one wall clock. Last activation or a sufficiently fresh poll outranks creation-time fallback. Filename precision and timing ambiguity limit attribution. Foundation text and image models do not get authority to invent the app.
3. File identity is stored as device/inode/birth. Device numbers can change across restart; when current path or inode/birth points to a known record, verify inode/birth plus SHA-256 (or the saved signature when no hash exists), recheck the file and atomically rebind the row and its journal. An exact known path with different/ambiguous identity or content is protected from automatic reprocessing. Reconciliation of interrupted intents precedes recovery. Indexes on current path and identity suffix avoid full scans for every new file. This is not a universal persistent file identifier and assumes ordinary non-adversarial filesystem use.
4. Wait for complete PNG/CRC, stable size/mtime and grace. Analyze and hash without changing pixels. Store rename intent and decision trace before `renameatx_np(RENAME_EXCL)`; recheck identity/signature/hash. Collisions use numeric suffixes. Recovery finishes matching intents or flags conflict; never overwrite.
5. Tagged app/category values are merged with user tags. Unfinished tags retry while running and on restart. Undo uses the journal, refuses replacement/modified data and occupied sources, and removes only service-added tags.
6. An already recorded screenshot may be manually renamed; track its verified identity without a second automatic rename. Removed pending items become missing. A new replacement at a previously known path is conservatively held for review if it cannot be reconciled.

## Search, operations and updates

FTS5 indexes filename, redacted OCR, app and category. Query tokens are escaped and combined as prefixes; top ten valid unmodified paths only. Search does not expose SQLite OCR to Spotlight. Historical baselined entries have filename-only search until explicitly analyzed in an approved backfill workflow. Status remains available when the folder has disappeared.

The watcher is event-driven with one-second app-history samples. Pause is durable; in-flight OCR may finish, but rename waits. Resume starts an owned job when necessary. `undo` and `warmup` unload the owned job and wait for both launchd removal and process exit before mutation/restart. Health and error messages do not include OCR text.

Update uses a timestamped backup, locally builds/signs the helper, pauses and waits for unload, persists a transaction marker atomically, runs a bounded one-image real-content warm-up, checks the relaunched job, then preserves the previous pause setting. It preserves configured OCR profile/resolution/languages and naming template. Source fixture selection and rollback are described in README. Rollback does not restore a stale database over newer journal entries. No setting or historical rename is changed without user authorization.

Backfill plans are 0400, digest-bound and perform no screenshot rename/tag writes. Apply revalidates the recorded template, targets and identity/hash/signature. Planning reserves case-folded, Unicode-normalized names as well as existing filesystem entries to avoid case-insensitive collisions. Batch failure after preflight can still be partial; each rename is journaled individually.
