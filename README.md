# ShotSense — staged native product

**Staged version 0.3.0, build 7 (6 November 2026).** [Feature inventory, gap analysis and staged scope](reports/EVOLUTION_PLAN.md) · [Changes, test evidence and remaining acceptance checks](reports/EVOLUTION_RESULTS.md).

**This build is not installed.** The desktop preview uses its own fixture library. [Read the product audit](PRODUCT_AUDIT.md) for confirmed fixes, evidence and limitations. The October 27 audit retained in `AUDIT_REPORT.md` is historical; its deployment statements do not describe this new staged version.

## Preview

Open `build/ShotSense.app` (keep it beside `build/demo`). It opens six generated screenshots, with no access to the production library by default. The preview's “Service stopped” status refers to the isolated fixture. Automation controls are disabled by default. It does not install anything or change capture settings.

Search names, apps, categories or recognized words; select with arrow keys; press Space for the enlarged zoomable preview. Command-F focuses search, Command-R refreshes, Command-Shift-R reveals, and Command-comma opens settings. Appearance is saved for this app only. Service settings are shown read-only.

Use the Screenshot menu or the image actions to annotate (Command-E), pin (Command-Shift-P), copy image pixels (Command-Shift-C), copy the full indexed/redacted text (Command-Option-C), or save a new PNG (Command-Shift-S). Drag an image into a compatible destination. Pinning the same capture again brings its existing floating window forward. The editor provides arrows, shapes, text, highlights, solid redaction, undo/redo and optional background/padding/shadow. Save Copy always creates a new file and refuses overwrites. Original screenshots stay unchanged. Edits are not saved as editable project documents; export before closing. Crop, owned capture, global shortcuts, scrolling capture and recording remain future work.

[Light screenshot](reports/ui-light.jpg) · [Dark screenshot](reports/ui-dark.jpg)

## Build

Requires Apple Silicon macOS 27, Swift Command Line Tools and the existing Python 3.13 runtime. No additional package downloads.

```sh
python3 scripts/build.py        # native helper + completed non-private fixture warm-up
python3 scripts/build_app.py    # native UI bundle; no install or launch
python3 scripts/make_demo.py    # first time only; refuses to overwrite the fixture DB
```

The demo builder only generates synthetic images. The helper warm-up reads the existing non-private `~/Documents/screenshot-warmup.png`, falling back to `~/Library/Application Support/ScreenshotManager/fixtures/screenshot-warmup.png`. Its temporary copy is deleted. It never chooses a private screenshot automatically.

The native bundle contains its own staged Python presentation code, uses ImageIO with an in-memory thumbnail cache, and defaults to `build/capture-demo/config.json`. The staging builder verifies the configured Personal Team Apple Development identity, signs a fresh candidate and verifies its bundle identifier and team before publishing it at `build/ShotSense.app`. See the [signing and Screen Recording checks](reports/CAPTURE_RESULTS.md#stable-signing-for-personal-use).

## Service and CLI

The original durable watcher, naming, Finder tags, FTS, pause/resume, safe undo and digest-approved backfill remain. Added read-only JSON commands:

```sh
python3 screenshots --config /path/to/config.json library --query "project atlas"
python3 screenshots --config /path/to/config.json library --scope attention
python3 screenshots --config /path/to/config.json inspect 42
python3 screenshots --config /path/to/config.json recognized-text 42
python3 screenshots --config /path/to/config.json status
```

`retry 42` and `cancel 42` queue requests for the **staged/new watcher**. They do not operate on completed or historical captures. Cancellation takes effect after any in-flight OCR finishes and keeps the file. A stopped watcher cannot apply a queued request until it restarts. A conflict must be resolved separately. Existing installed code has not gained these commands yet.

Explicitly passing `--config /path/to/config.json` to the app selects another library. `--allow-controls` enables automation controls, so only use it with an intentionally chosen configuration and the matching staged/new service. Do not use these switches to change production until deployment is approved.

## Tests

```sh
PYTHONPATH=. python3 -m unittest discover -s tests
python3 tests/integration.py --work /absolute/path/to/a-new-isolated-folder
python3 tests/reboot_launchd.py
python3 tests/controls_launchd.py
python3 tests/product_benchmark.py
python3 tests/native_snapshot.py
python3 tests/native_annotation.py
python3 tests/native_product.py
python3 tests/native_lifecycle.py
```

The launchd tests use disposable labels and remove them afterward. The reboot test simulates a changed device identifier; it does not reboot the Mac. All image mutations are confined to fixture folders. Native OCR fixtures and UI evidence are documented in the audit.

## Deployment boundary

Do not run `scripts/update.command` without fresh approval. The inherited backend updater creates a timestamped backup/rollback, completes real-content warm-up, preserves pause/settings, and restores the old version on failure. It excludes `build` output. It does **not** install the new desktop UI; that deployment remains a separate, reviewable transaction. No production installer was run in this redesign.

No screenshot deletion, unapproved historical renaming, cloud provider, new permission, shell profile edit, capture destination change or iOS companion was introduced.
