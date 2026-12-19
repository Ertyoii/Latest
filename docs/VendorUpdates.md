# Vendor update checks

The [catalog checker](../Latest/Platform/Homebrew/HomebrewUpdateChecker.swift) chooses an action for the installed copy. The action rechecks eligibility before making changes. Opening an installer or finding a newer file on disk is insufficient evidence of a successful update.

| Route | Required evidence | Completion check |
| --- | --- | --- |
| [Standalone or managed cask](../Latest/Platform/Homebrew/StandaloneCask.swift) | Matching product, channel, release host, checksum and bundle. Homebrew ownership also needs a receipt and a link to this installation. | A verified candidate replaces the original with rollback on a failed move. A delegated upgrade must leave the expected signed app and a matching receipt. |
| [Open or restart](../Latest/Platform/Download/StagedAppUpdate.swift) | Stable Discord launcher and signed staged host, or an Obsidian payload distinct from the one loaded in the current session. | A fresh process must be running the expected Discord host or must have loaded the expected Obsidian archive. |
| [Vendor package](../Latest/Platform/Download/VendorPackageUpdate.swift) | An eligible standard Zoom, Garmin Express or unified Acrobat DC installation. The user confirms this app separately. | The signed helper and client each verify the resulting signed app and exact version. |
| [Guided installer](../Latest/Platform/Download/GuidedInstaller.swift) | A verified ExpressVPN or Logitech installer app, or Samsung’s signed Mac package with the expected components. | After handoff, Latest checks the installed client and publisher. The user controls installer choices, authorization and any Mac restart. |
| External | Authenticated downloads, unsupported configurations or a vendor-only download page. | Refresh after the vendor finishes. |

The [helper protocol](../Latest/Platform/InstallHelper/UpdateInstallerProtocol.swift) keeps vendor packages separate from App Store purchases. The vendor method accepts a file descriptor, product identifier, original and target versions, and digest. The helper copies a bounded regular file into private storage and independently checks the digest, Gatekeeper assessment, installer signing team, component metadata and upgrade direction. It also checks that the signed installation still matches the original version immediately before starting. It derives the target locally. It never writes an App Store receipt for a vendor update. Samsung, Logitech and ExpressVPN cannot be passed to this method.

## Run the checks

`./script/test.sh --background` runs the offline regression tests. The optional [local preflight](../Tests/Updating/VendorUpdateTest.swift) uses installed apps and previously downloaded samples. It mounts images read-only, extracts temporary copies, verifies signatures and checks action selection. It never invokes an update, launches an installer, quits an app or registers the helper. macOS may contact Apple during trust assessment.

Place one or more rows of inputs in `build/vendor-audit/` on a Mac with the corresponding standard installations. For each cask, save the JSON from `https://formulae.brew.sh/api/cask/<token>.json` using the indicated name. Use the matching vendor archive for this Mac’s architecture. Keep samples outside version control.

| Metadata file | Additional file |
| --- | --- |
| `blender.json` | `Blender.dmg` for the current non-LTS channel |
| `notion.json` | `Notion.dmg` |
| `tldraw.json` | `tldraw.dmg` |
| `discord.json` | The staged host is detected locally when present |
| [`obsidian-release.json`](https://raw.githubusercontent.com/obsidianmd/obsidian-releases/master/desktop-releases.json) | The installed channel preference and payload are read locally |
| `zoom.json` | `Zoom.pkg` |
| `garmin-express.json` | `Garmin.dmg` |
| [`acrobat-current.txt`](https://armmf.adobe.com/arm-manifests/mac/AcrobatDC/acrobatSCA/current_version.txt) | `AcrobatSCA.dmg` from the corresponding Adobe unified DC patch release |
| `expressvpn.json` | `ExpressVPN.zip` |
| `logi-options+.json` | `Logi.zip` |
| `samsung-magician.json` | `Samsung.pkg` |
| `send-to-kindle.json` | None |

To exercise name collisions and exclusions in the full catalog, also copy `RepositoryCache.json` and `UnsupportedApps.plist` from Latest Dev’s cache into the same directory. Use the same release snapshot as the selected archives. The test disables writes to the catalog cache.

```sh
TEST_RUNNER_LATEST_VENDOR_PREFLIGHT="$PWD/build/vendor-audit" \
LATEST_VENDOR_PREFLIGHT="$PWD/build/vendor-audit" \
./script/test.sh --background -only-testing:'Latest Tests/VendorUpdateTest/testLocalVendorPreflight'
```

The preflight also checks related Amazon and Logitech components when present, plus the local Latest Dev build. For standalone candidates it supplies an older test version while checking the actual installed signing identity. A passing result establishes eligibility and artifact validation. Real helper authorization, account-dependent downloads, installer prompts, relaunches and recovery after a live update require separate interactive testing.
