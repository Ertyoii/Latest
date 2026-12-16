# Latest

A macOS utility that finds updates for App Store, Sparkle, and Homebrew applications. This fork is maintained by [ertyoii](https://github.com/Ertyoii) and targets macOS 27+.

![Latest](latest.png)

## Development

Use Xcode 27 or later and `ripgrep` on macOS 27 or later. Development and CI use `master`.

```sh
brew install ripgrep
./script/build_and_run.sh
./script/test.sh --background
./script/format.sh --check
./script/lint.sh
```

`./script/build_and_run.sh --help` lists launch and debugging modes. Use `run --signed` for an Apple Development build. The app and installation helper need the same signing identity.

### Choosing tests

Use **Tests (Background)** in Codex to keep working on your Mac while checks run.

| Command | What runs | Desktop impact |
| --- | --- | --- |
| `./script/test.sh` | Fast unit tests under `xctest` | No application host |
| `./script/test.sh --integration` | Hosted services, storage, offscreen SwiftUI and WebKit | No foreground activation |
| `./script/test.sh --background` | Unit and integration tests | No foreground activation |
| `./script/test.sh --ui` | Production windows, input and visual checks | Can take keyboard focus |
| `./script/test.sh --all` | All three plans in sequence, as in CI | Includes foreground tests |

Each invocation runs script regressions and architecture checks once. Add `--coverage` to collect coverage. Use one mode at a time. With `--all`, a focused class or method starts only its owning plan. Selecting the entire `Latest Tests` target includes UI tests.

```sh
./script/test.sh -only-testing:'Latest Unit Tests/VersionParserTest/testBuildNumberParsing'
./script/test.sh --integration -only-testing:'Latest Tests/UpdateQueueTest'
```

The script checks focused selections against the Xcode results. A misspelled method or a class under the wrong target fails the run even if other tests passed.

In Xcode, the `Latest Unit Tests` scheme compiles production sources directly into an unhosted test bundle. The `Latest` scheme defaults to `LatestIntegration`. Select `LatestUI` only when the desktop is available.

Run `./script/format.sh` to apply formatting. The lint script verifies the pinned SwiftLint download. `./script/lint.sh --analyze` builds both schemes without launching apps. Review unused declarations for runtime, conditional and cross-module callers before removal.

## Reading the code

The [development guide](docs/Development.md) links features to their tests and explains identity, concurrency and installer constraints.

| Directory | Responsibility |
| --- | --- |
| `Latest/App` | Assembly, scenes, commands, and lifecycle |
| `Latest/Domain` | Immutable app metadata and version rules |
| `Latest/Features` | SwiftUI presentation and feature state |
| `Latest/Services` | Discovery, update checking, and release notes |
| `Latest/Platform` | AppKit, WebKit compatibility, update sources, and installers |
| `Latest/Support` | Preferences, presentation helpers, and shared infrastructure |
| `Tests` | Behavior, integration, visual, and performance contracts |
| `script` | Local build, validation, measurement, and audit commands |

## Using Latest

On launch, Latest shows the last local inventory while it rescans each configured folder. Search, selection, Open and Reveal in Finder work during discovery. Updates become available as providers respond.

During a scan, visible apps share the Installed Apps section. Name sorting uses app name and installed path. Date sorting uses the installed modification date until the scan finishes, then the displayed date in each section. Provider timing does not change the relative order of visible apps. Selection follows the installed path.

The detail header updates immediately. Keyboard navigation waits for selection to settle before loading notes. A click loads them immediately. Closing the last window quits Latest.

## Updating applications

- **Mac App Store.** Click Update to install in Latest. If macOS requires helper approval, Latest prompts once for the batch and continues when you return. Other updates can proceed. The detail header shows downloaded bytes and installation progress. A failed update offers Retry and the app’s Store page. Choose the App Store in General settings to send all Store updates there. Wrapped iOS apps always open there.
- **Sparkle.** If an app declines to quit, save your work and click Retry. Cancellation is unavailable after Sparkle takes over installation.
- **Standalone apps.** Latest can replace Docker Desktop, Telegram Desktop, Zed, Chrome, Bruno, 1Password and Delta. It fetches fresh metadata, verifies available checksums, signing identity, architecture and minimum OS, and keeps the original until replacement succeeds. Running apps require confirmation to quit and reopen. Homebrew downloads require the expected cask and bundle identifier.
- **Discord.** The launcher in Applications can show an older version than the app you run. Latest checks the running copy and refreshes it when Discord launches. When Discord is closed, Latest uses a newer copy only if macOS lists one valid host in Discord’s Application Support folder. Discord handles installation through its own updater.
- **Obsidian.** Latest reads the ASAR version and verifies public payload checksums and RSA signatures. Authenticated updates open Obsidian. Incompatible launchers open the official installer page.

## Release notes

The bundled [Latest Dev notes](Latest/Resources/LatestReleaseNotes.json) match the installed version exactly. The release menu opens this fork’s GitHub releases. Automatic self-updates require a signed appcast.

Notes can load even when a check fails. The vendor catalog provides a fallback for missing or metadata-only sources. Latest retries approximate version matches so a recovered source can replace them. Older RTF caches remain readable.

```sh
./script/audit_release_notes.sh
./script/audit_release_notes.sh --installed
./script/audit_release_notes.sh --catalog /path/to/cask.json
```

The default audit is offline. Live audits save reports and HTML under `build/` and use an isolated cache. `audit_release_note_coverage.sh` checks source routes, not whether the remote notes are usable.

## Performance and visual checks

```sh
./script/benchmark_complexity.sh
./script/benchmark_app.sh current
```

The complexity benchmark runs offline and includes offscreen layout. The app benchmark opens windows and takes focus. Compare results on the same hardware and workload. Reports and test output go under `build/`.

See the [Release measurements and reproduction steps](docs/Performance.md) for timings, CPU and memory comparisons, and the limits of the fixtures.

[MainWindowAppearanceTest](Tests/App/MainWindowAppearanceTest.swift) compares inactive windows against same-host originals in `build/production-visual-reference/main-window-scene-inactive`. It skips when that folder is absent. Captures go to `build/production-visuals/main-window-scene`. Preserve reviewed originals and their provenance when cleaning build output.

## License

Based on [Latest by Max Langer and contributors](https://github.com/mangerlahn/Latest). Fork modifications © 2026 ertyoii. Upstream and dependency notices are retained. Full GPL and Sparkle notices are available offline in Help → Licenses.

Distributed under [GPL version 3](LICENSE.md). Binary distributions must include corresponding source. This software comes without warranty.
