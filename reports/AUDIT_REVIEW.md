# Review of the November 19 ShotSense audit

Reviewed against the Developer working copy. Changes are in source. The packaged candidate and rollback predate this review.

| Finding | Decision |
|---|---|
| 1–2. Sensitive OCR in filenames and search | Extended line masking to underscore and camel-case secret names and recognizable labelled phone, IBAN, card and SSN values. Kept ordinary words and the app name 1Password intact. Unlabelled numbers and arbitrary secrets remain possible. Existing filenames and indexed text were outside the change. |
| 3. Invalid dates prevent first baseline | Existing files with impossible screenshot dates now use filesystem birth time and stay historical. New arrivals still undergo strict validation. |
| 4–5. Edited or atomically replaced screenshots | Keep the current identity check. Simply refreshing the signature and clearing OCR would admit changed content without restoring search or reconciling its journal history. Design explicit reindexing without renaming, with undo, crash recovery and stale text tests first. Deferred the proposed unbounded warning-deduplication set too. |
| 6. Search input | The Swift bridge passes the search term as a single option assignment. Punctuation returns zero matches, whitespace still lists the library, and existing limits remain. Excessively long searches still use the generic bridge error. |
| 7. Watcher scans | The wide row lookup is present. Measure event-driven and busy scans on macOS before changing which files get revisited. The Linux timing does not establish the benefit on this Mac. |
| 8. Capture attribution | The publisher writes provenance, but the organizer does not read it. A follow-up should validate bounded metadata and establish precedence over foreground history before it can change filenames or tags. |
| 9 and 13. Permission copy and duplicate refresh | Already addressed in the Developer source. The UI describes native still captures and the combined library/status request uses one process. |
| 10 and 14. Shortcuts | A valid saved choice now survives a failed registration at startup. Invalid values still reset. A read-only Carbon query on this Mac returned the Command bit as 256 for Space shortcuts, consistent with the existing Carbon comparison. |
| 11, 12 and 15. Picker, uniform-image check and overlay | Kept existing behavior. A picker cache can become stale while windows move. The pixel scan and defaults observer are candidates for isolated measurement before changing them. |

Verification used synthetic fixtures. All 162 Python tests passed, including baseline, search and redaction regressions. The native shortcut and product harnesses passed. The full Swift app compiled for arm64 macOS 27 and the existing packaged candidate passed strict signature verification. No library migration or packaged release was performed.
