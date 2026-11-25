# ShotSense 0.4 personal staging readiness

**The candidate runs independently on the test Mac. Keep the verified 0.4 build as the daily-use reference.** Bundling eliminated the external Python and helper paths. Combining two queries roughly halved refresh CPU within either runtime. The packaged app still took 93 ms to refresh the library, up from 56 ms, and occupies 26.3 MiB on disk, up from 4.8 MiB.

## Performance

Measured on an Apple M5 MacBook Air with 16 GiB RAM and macOS 27.2. The fixture contains 2,000 indexed synthetic PNGs, including four distinct 3840 × 2160 images. All tests used isolated staging storage.

| Operation | Verified 0.4 | Packaged candidate |
|---|---:|---:|
| List first page, warm median wall time | 52.6 ms | 99.9 ms |
| Full-text search, warm median | 55.2 ms | 103.6 ms |
| Inspect one record, warm median | 49.9 ms | 103.1 ms |
| Read health, warm median | 50.4 ms | 93.7 ms |
| Refresh page and health, median child CPU / wall | 101.7 / 54.3 ms | 92.6 / 94.7 ms |
| Refresh through the running Swift app, median | 55.7 ms | 93.5 ms |

The original interpreter took 13.7 ms just to start and exit. Listing inside an already running interpreter took 1.6–1.7 ms. The first list call took 54.5 ms on the original, 849 ms on the first frozen-package trial, and 99.1 ms on the final package trial. These are first calls in each batch with macOS caching active. A post-reboot cold start was outside this test.

The previous refresh launched two interpreters concurrently. The new optional combined response preserved the old CLI response for ordinary callers. On identical source and runtime, two calls versus one took **87.5 versus 43.5 ms** of child CPU with host Python, and **194.7 versus 92.6 ms** with bundled Python. The corresponding wall times were 47.4 versus 45.7 ms and 101.1 versus 94.7 ms. First page, second page and empty-search combined results matched the separate queries. A foreground refresh still launches a child. The 10-second poll checks activity and working state and requests only health when the loaded list exceeds 100 rows.

| Scenario | Verified process-tree footprint, MiB | Packaged process-tree footprint, MiB |
|---|---:|---:|
| Foreground idle, median | 103.7 / 112.5 | 107.2 / 106.5 |
| Scroll 300 loaded rows in the 2,000-record library, peak | 152.1 / 146.3 | 135.0 / 136.0 |
| Four simultaneous 4K pins, peak | 258.9 / 256.6 | 253.5 / 246.0 |
| Annotate and flatten one 4K image, peak | 275.9 / 299.2 | 271.5 / 283.5 |
| Five 1600 × 1000 synthetic window captures with PNG encoding, peak | 255.0 / 246.4 | 241.4 / 240.8 |

Each pair shows two separate app launches. Footprints sum Darwin physical footprint for the app and its live descendants, polled about every 50 ms. Short-lived peaks can be missed. WindowServer and OS-managed Vision memory are outside that total. Scenarios ran in the table order and can retain allocations from an earlier phase. Scrolling advanced 5,972 points in both builds. UI process CPU during scrolling was 841 / 857 ms before and 781 / 1,128 ms after. **A sustained memory reduction or smoother scrolling was not established.** The test recorded neither frame-time percentiles nor long-session growth.

Instruments Time Profiler recorded 2,266 on-CPU samples during the packaged UI workload. The leading leaf modules were libz (317), Swift runtime (253) and SwiftUICore (199). The five-second idle baseline yielded one sample. PNG compression/decompression merits a focused trace before changing image quality or ownership. In the uninstrumented first-launch smoke test, one Vision OCR invocation took 25.76 seconds for a 1200 × 600 PNG. Three subsequent fresh helper processes on identical pixels recognized the text in 0.13–0.23 seconds wall time. The source of the first-call delay remains open.

## Packaging and real-app verification

- The separate Apple Silicon bundle contains the SwiftUI/AppKit app, a one-directory CPython 3.13.16 organizer, SQLite with FTS5, its extension libraries and a signed Swift helper for Vision, Finder tags and foreground-app observation. The build uses Xcode tools, Homebrew inputs and PyInstaller 6.17.0. The packaged app uses macOS frameworks and bundled libraries. Vision uses the system recognition assets. Foundation Models remain optional and disabled in a new staging library. Model-enabled behavior was outside this trial.
- On first launch, the app initializes its own staging folder at `~/Library/Application Support/local.shotsense.library.staging/Library`. It contains Screenshots, config.json and state with SQLite, journal, lock and bounded logs. An existing adjacent capture-demo takes precedence, retaining the established staging workflow. The packaged helper path is resolved in memory. First-launch testing caught a stale temporary-folder binding in the empty database. The fix records the final location before atomic publication.
- macOS LaunchServices launched the final uninstrumented app from a minimal environment. Its parent was launchd (PID 1). The app started its own watcher and the watcher started its bundled app-history helper. From an empty library, it recognized, renamed and Finder-tagged a synthetic PNG. Its SHA-256 survived the rename. After normal quit all three recorded processes exited. A new process tree appeared 0.47 s after relaunch, and the actual library window showed the organized result and **Ready for your next capture**. The staging LaunchAgent was absent. A second launch from a freshly extracted ZIP in another directory loaded the embedded Python framework with no Homebrew or Xcode text mappings in the organizer. Developer apps stayed open during observation. They supplied no runtime process or service. Crash recovery after force-quit and cold login were outside this test.
- Two separately compiled, signed QA app executables used the existing ScreenCapture grant and returned real pixels from a synthetic window on the same Mac. They exercised the production encoder, four pin panels, editor and SwiftUI scroll view. The capture measurement selected the fixture by window ID. The uninstrumented release smoke test exercised ingestion and relaunch. This pass did not repeat the manual picker actions on the final ZIP.
- The final bundle and all 58 Mach-O files passed strict signature verification under team `497VKRWC9S`. Inspection found only system or bundle-relative dynamic-library references and search paths, with internal symlinks resolving inside the bundle. No provisioning profile was embedded or needed for the tested local launch. The Apple Development identity is `15A5630018D8A972C56B607DD8D195423AA88159`, expiring 18 November 2027 at 21:58:54 UTC. The designated requirement matches verified 0.4. Renew the development identity and recheck ScreenCapture before relying on a renewal. This build targets arm64 macOS 27+, and Gatekeeper distribution, notarization and a second Mac remain untested.
- The verified staging executable retained CDHash `ae9817ba0a47da4ae8184bbbfda896509065af27`. The candidate CDHash is `d4729670a54851aac3ec200c2a17129522435bba`. Both existing screenshot libraries, production, macOS permissions and the earlier ad-hoc rollback were preserved. The new private staging library contains one synthetic verification image. All candidate instances were quit after testing.

The regression run passed all 159 Python tests and the native product, immutable snapshot/export and pin-key checks. The native capture publisher integration also completed three concurrent synthetic captures with exactly three renames, preserved bytes, Finder tags, searchable OCR and retained capture provenance.

## Artifacts and reproduction

[Signed candidate ZIP](../build/personal-staging/ShotSense-0.4-personal-staging.zip) · [Verified 0.4 rollback ZIP](../build/rollbacks/ShotSense-0.4.0-build8-apple-ae9817ba.zip) · [Signature inventory and exact designated requirement](readiness/package.json) · [Native measurements](readiness/ui.json) · [Instruments summary](readiness/instruments.json) · [Standalone smoke evidence](readiness/standalone.json)

The candidate ZIP SHA-256 is `e81a2c22456f73407079e3748b14221c3bde4e303093eaaffa1be5f98687f531`. The verified rollback ZIP SHA-256 is `61e4326a8d1aa7814870271cad5bc400f9e8e37df71b0c58ddd2ab8dd0ffc0a7`. Both unpacked signatures were checked. To try the candidate, quit the other ShotSense staging instance, extract the ZIP into a separate folder and open ShotSense there. The two builds share the staging identity and global shortcuts.

From the product directory, reproduce the fixture and original bridge timings with the Python interpreter recorded in the original app's Info.plist. Supply a fresh system temporary directory each time.

```sh
bench=$(mktemp -d)
python3 tests/readiness_bridge.py "$bench/capture-demo" --create \
  --backend "$PWD/build/ShotSense.app/Contents/Resources/backend"
organizer="$PWD/build/personal-staging/ShotSense.app/Contents/Helpers/ShotSenseOrganizer.app/Contents/MacOS/ShotSenseOrganizer"
python3 tests/readiness_bridge.py "$bench/capture-demo" --bundled --combined --executable "$organizer"
python3 tests/readiness_ui.py build/personal-staging/ShotSense.app native/App "$bench/capture-demo" "$bench/results"
python3 tests/readiness_package.py build/personal-staging/ShotSense.app
```

Each bridge batch measures one first call and 12 repeats, using elapsed time and waited-for child CPU. For the original native baseline, copy native/App into a temporary directory, apply readiness/baseline-ui.patch there with patch -p1, and pass that source and the verified original app to the same UI runner in a separate temporary fixture. The UI runner signs only the disposable test copy. Build the candidate with scripts/build_portable.py using a packaging venv containing PyInstaller 6.17.0 and the verified staging signing identity.

## Next increment

1. Prototype a read-only query channel to an app-owned organizer process. Keep the existing bounded CLI fallback, verify responses after worker restart or database mutation, and compare native search and refresh p50/p95 against 0.4 before adopting it.
2. Measure first OCR after login versus subsequent OCR across several launches with the same synthetic pixels. This 25.76-second outlier has a larger user impact than a typical library refresh.
3. Trace pin and annotation allocations on low-compressibility 4K images. If decoded pixels dominate, trial display-sized pin previews while retaining the original bytes for copy and export. Verify large-window sharpness and byte-identical exports before changing the current limits.
