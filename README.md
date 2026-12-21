# ShotSense

ShotSense is a local-first macOS app that captures screenshots, indexes their text with OCR, names files and searches the library from SwiftUI or the `screenshots` CLI.

## Quick start

Use Apple Silicon, macOS 27, full Xcode and Python 3.13. From the repository root, build the helper and app without installing either.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swiftc -O -parse-as-library native/Helper.swift -o native/screenshot-helper
codesign --force --sign - native/screenshot-helper
python3 scripts/build_app.py
./screenshots --help
```

The build produces `build/ShotSense.app` and a demo configuration. See [build_app.py](scripts/build_app.py) for the bundle version, 0.6.2 (build 18).

## What it does

Capture a region or window, annotate a copy and look up screenshots by recognized text. Screen capture requires Screen Recording permission. The [example configuration](config.example.json) describes the screenshot folder, local state and helper path. Point these at your own directories before processing real files.

## Stack and project structure

- [native](native) contains the SwiftUI app and Swift OCR helper.
- [screenshot_manager](screenshot_manager) contains the Python indexer, naming logic and search commands.
- [screenshots](screenshots) is an executable Python entry point for the CLI.

## Tests

After building the helper, run `python3 -m unittest discover -s tests`. CI compiles the Python sources and runs the suites independent of the macOS 27 helper. Core, follow-up and macOS 27 fixture tests run locally. Interactive Swift capture harnesses require a desktop and capture permission, so they run separately.

## Results

The CLI returns matching library entries. The demo library is separate from your personal screenshots.

## License

[MIT](LICENSE)
