# ShotSense

ShotSense is a local-first macOS app that captures screenshots, indexes their text with OCR, names files and searches the library from SwiftUI or the `screenshots` CLI.

![ShotSense library showing synthetic research notes and recognized text](assets/library.png)

## Quick start

Use Apple Silicon, macOS 27, full Xcode and Python 3.13. From the repository root, build the helper and app without installing either.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swiftc -O -parse-as-library native/Helper.swift -o native/screenshot-helper
codesign --force --sign - native/screenshot-helper
python3 scripts/build_app.py --preview
./screenshots --config build/capture-demo/config.json library --query research
open build/ShotSense.app --args --fixture
```

The build produces `build/ShotSense.app` and a demo configuration. See [build_app.py](scripts/build_app.py) for the bundle version, 0.6.10 (build 32).

## Running the preview

Keep the app beside `capture-demo`. The source build uses a separate bundle identifier, an ad hoc signature and synthetic files. It depends on the Python interpreter used at build time. Rebuild from source if you move the checkout. There is no notarized installer in this repository. The release scripts are for a separately signed local installation. They are unnecessary for the preview.

## What it does

Capture a region or window, annotate a copy and look up screenshots by recognized text. Screen capture requires Screen Recording permission. The [example configuration](config.example.json) describes the screenshot folder, local state and helper path. Point these at your own directories before processing real files.

Use the library to filter by date or app. Quick Access lets you copy, drag or annotate a new capture. The recordings view reads videos separately from the screenshot index.

## Architecture and trade-offs

The app loads pages of metadata through a Python read session. Thumbnails are cached while browsing and released when the library closes. A filesystem journal records moves so an interrupted rename can be reconciled with SQLite. A file can remain available while changed pixels are waiting for fresh OCR. Optional model features are separate from text indexing. Original pixels require explicit opt-in.

## Stack and project structure

- [native](native) contains the SwiftUI app and Swift OCR helper.
- [screenshot_manager](screenshot_manager) contains the Python indexer, naming logic and search commands.
- [screenshots](screenshots) is an executable Python entry point for the CLI.

## Tests

After building the helper, run `python3 -m unittest discover -s tests`. CI compiles the Python sources and runs the suites independent of the macOS 27 helper. Run the full suite locally on macOS 27. For synthetic Swift checks run `python3 tests/native_snapshot.py`, `python3 tests/native_library_browser.py` and `python3 tests/native_automation_url.py` with the same Xcode selection. Interactive Swift capture harnesses require a desktop and capture permission, so they run separately.

## Results

The CLI returns matching library entries. The demo library is separate from your personal screenshots.

## License

[MIT](LICENSE)
