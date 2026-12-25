# Latest

A macOS utility that finds updates for App Store, Sparkle, and Homebrew applications. This fork is maintained by [ertyoii](https://github.com/Ertyoii) and targets macOS 27+.

![Latest](latest.png)

## Development

Use Xcode 27 or later and `ripgrep` on macOS 27 or later. Pull requests and pushes to `master` run script tests, Xcode project configuration checks and SwiftLint on `macos-latest`. To also check formatting, analyze declarations and run the full app suite, select **Actions → macOS CI → Run workflow**. The full job requires an available `xcode-27` runner.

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
| `./script/test.sh --all` | All three plans in sequence, as in the manual CI run | Includes foreground tests |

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
- **Standalone apps.** Latest can replace Docker Desktop, Telegram Desktop, Zed, Chrome, Bruno, 1Password, Delta, Blender, Notion and tldraw office. It checks the release, signing identity, architecture, minimum OS and available checksums, and keeps the original until replacement succeeds. Running apps require confirmation to quit and reopen.
- **Blender, Notion and tldraw office.** Latest requires a matching cask, vendor download and SHA-256. A Homebrew receipt and link to the same installation let Latest delegate that cask to Homebrew. Blender LTS stays on its installed series. Portable Blender copies and Notion installations with forced update restrictions remain with the vendor.
- **Discord and Obsidian.** The green Supported badge stays visible before and after updates on stable Discord and compatible Obsidian installations. Click it for prerequisites. Let Discord download its update or download early access releases in Obsidian, then refresh Latest. Open or restart Discord from Latest to verify the signed version that starts. Keep Obsidian running so Latest can restart it and check which version loaded. Latest can download compatible public Obsidian releases directly and verifies their checksum and RSA signature.
- **Zoom, Garmin Express and Acrobat.** Eligible installations use a signed helper and an individually confirmed vendor package. Finish meetings, device syncs or document edits first. macOS may require approval. Package installers can change services and cannot be rolled back by Latest. Acrobat patching requires a registered unified DC installation on a supported channel.
- **Guided updates.** For ExpressVPN, Logi Options+ and Samsung Magician, Latest verifies the official installer and opens its interface. Follow the prompts to finish. Samsung may require driver changes and a Mac restart. Latest checks the Mac application version and leaves device firmware alone. Send to Kindle opens Amazon’s Mac download page.
- **Related components.** Search for USB File Manager, the Send to Kindle uninstaller or LogiPluginService to find the associated app. Expand Related components to see each version. You can open USB File Manager or reveal the other components in Finder. Latest Dev builds without an update feed are labeled as local builds.

Update All skips individual confirmations, restart and launch actions, and vendor installer handoffs. A failed vendor update offers a retry and a link to the vendor’s website. See [vendor update checks](docs/VendorUpdates.md) for the read-only validation procedure.

### Let the App Store install updates

Choose **Settings → General → Install App Store updates with → App Store**. By default, you finish the update in the App Store. This setting leaves earlier entries in Updated Recently unchanged.

On macOS 27.3 or later you can optionally enable **Start individual updates with one click**. Choose **Request App Store Access…** and grant access only to **App Store** using [Choose Apps](https://support.apple.com/en-us/149699). Keep Latest in front while it checks the update. You can leave the other app running. If the App Store asks you to quit it, save your work before continuing.

- To test a pending update safely, right-click **Update** in the detail pane and choose **Check Without Updating**. Latest requests the product page in the background and checks the button without pressing it.
- To proceed, click **Update** in Latest. It repeats the checks and tries to press the verified button once. You do not need to open the App Store first. Apple may bring a sign-in or confirmation dialog forward.
- If Latest cannot verify the button or the result, use **Open App Store** to check manually. A sent request does not confirm installation. Apple controls update history.

This option covers single native Mac apps. Bulk updates and wrapped iOS apps still require manual action in the App Store. Turn off one-click updates to return to manual mode, or choose **Latest** to use the original installer.

## Release notes

The bundled [Latest Dev notes](Latest/Resources/LatestReleaseNotes.json) match the installed version exactly. The release menu opens this fork’s GitHub releases. Automatic self-updates require a signed appcast.

Notes can load even when a check fails. The vendor catalog provides a fallback for missing or metadata-only sources. Latest retries approximate version matches so a recovered source can replace them. Older RTF caches remain readable.

```sh
./script/audit_release_notes.sh
./script/audit_release_notes.sh --installed
./script/audit_release_notes.sh --catalog /path/to/cask.json
```

The default audit is offline. Live audits use an isolated cache and save reports and HTML under `build/`. They flag malformed notes, including installer indexes, mixed releases and broken heading links. The reports list unavailable notes separately. Use `audit_release_note_coverage.sh` to check source routes only.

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
