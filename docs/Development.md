# Working on Latest

Start with the behavior you want to change. The [README](../README.md) lists the test commands.

| Behavior | Start here | Regression coverage |
| --- | --- | --- |
| Launch and window lifecycle | [Entry point](../Latest/App/main.swift), [environment](../Latest/App/AppEnvironment.swift) | [ApplicationLifecycleTest](../Tests/App/ApplicationLifecycleTest.swift) |
| Discovery and refresh | [AppDataStore](../Latest/Services/AppDiscovery/AppDataStore.swift), [UpdateCheckCoordinator](../Latest/Services/UpdateChecking/UpdateCheckCoordinator.swift) | [Discovery](../Tests/UpdateChecking/UpdateCheckDiscoveryTest.swift), [scheduling](../Tests/UpdateChecking/UpdateCheckSchedulingTest.swift) |
| Search and selection | [AppListSnapshot](../Latest/Features/Updates/AppListSnapshot.swift), [UpdatesListViewModel](../Latest/Features/Updates/UpdatesListViewModel.swift), [scroll list](../Latest/Features/Updates/UpdatesScrollList.swift) | [Ordering](../Tests/Updates/AppListSnapshotTest.swift), [rendering](../Tests/Updates/SidebarRenderingTest.swift), [input](../Tests/Updates/SidebarInteractionTest.swift) |
| Notes and cache refresh | [Detail model](../Latest/Features/ReleaseNotes/ReleaseNotesDetailViewModel.swift), [provider](../Latest/Services/ReleaseNotes/ReleaseNotesProvider.swift), [pipeline](../Latest/Services/ReleaseNotes/ReleaseNotesPipeline.swift) | [Selection races](../Tests/ReleaseNotes/ReleaseNotesDetailViewModelTest.swift), [persistence](../Tests/ReleaseNotes/ReleaseNotesPersistentCacheTest.swift) |
| Update actions | [AppUpdating](../Latest/Services/Updating/AppUpdating.swift), [queue](../Latest/Services/Updating/UpdateQueue.swift), [detail controls](../Latest/Features/ReleaseNotes/UpdateActionView.swift) | [Commands](../Tests/App/AppDependencyBoundaryTest.swift), [install lifecycle](../Tests/Updating/AppUpdatingBoundaryTest.swift) |
| Vendor updates | [Routes and validation](VendorUpdates.md), [package checks](../Latest/Platform/InstallHelper/VendorPackage.swift) | [Vendor offers and local preflight](../Tests/Updating/VendorUpdateTest.swift), [helper readiness](../Tests/Updating/InstallHelperTest.swift) |

## Identity and freshness

Two installations can share a name and bundle identifier. Selection follows the installed path. A refresh can change support, notes or actions without changing the installed version, so views that display that metadata need the fresh object even when the values compare equal.

[Version](../Latest/Domain/Version/Version.swift) uses the installed app’s build number to decide whether to fall back to the displayed version. That comparison is directional. Use independent sort keys for ordering.

A new scan can begin while a provider is suspended. Checking the generation and accepting a result must be atomic. A completed installation can also invalidate an earlier check within the same generation.

## Installation boundaries

[AppStoreUpdateOffer](../Latest/Platform/AppStore/AppStoreUpdateOffer.swift) accepts a free update offer (`SWUPD`) for the selected product and version. Missing or stale offers fall back to redownload (`STDRDL`). Send one request per attempt. Apple controls the Updated Recently list.

[AppStoreHandoff](../Latest/Platform/AppStore/AppStoreHandoff.swift) handles opt-in, single-app requests on macOS 27.3+. Only the settings button asks macOS for access to `com.apple.AppStore`. The handoff verifies the installed bundle, receipt, Spotlight product ID, version and path, then opens the validated URL with [activation disabled](https://developer.apple.com/documentation/appkit/nsworkspace/openconfiguration/activates). The target app may be running. Leave quit prompts to the App Store. Latest must stay active and the system App Store must stay in the background. Never activate, hide or quit either app to restore focus.

[The matcher](../Latest/Platform/AppStore/AppStoreUpdateButton.swift) requires one nonmodal window, the exact product title, developer and current version, and one stable Update button in the primary header. On macOS 27.3.1 the Caffeinated product page showed `AppStore.offerButton[state=update]`, then `loading`, `downloading` and `open` after a successful request. A layout, state or language mismatch should stop the request. The preview ends before [AXPress](https://developer.apple.com/documentation/applicationservices/1462091-axuielementperformaction). A timeout can still mean the action ran. After any press, suppress further presses for this product and version in the same process. Never start a second installer on failure.

To test the handoff, run these checks in order.

1. Run `./script/test.sh --background` for [offline tests](../Tests/UpdateChecking/AppStoreHandoffTest.swift), opt-in settings, routing and cancellation. Keep test preferences in separate suites.
2. Optionally run `./script/test_app_store_handoff.sh` in a macOS GUI session that already allows the runner to use Accessibility. The [probe](../script/tests/AppStoreHandoffProbe.swift) uses only its own windowless child and a native NSButton. It checks callback counts, a delayed reply, unsafe windows, and focus. Leave focus unchanged. A noAccess error means the runner cannot read the fixture. Skip the probe instead of granting broad control.
3. With a real pending Mac update, leave the target running and use **Check Without Updating** from the detail button’s context menu. Verify that Latest stays in front, the target keeps running and the offer remains available. A successful preview does not authorize a later press.
4. For an intended update, click **Update** once. Check the App Store’s progress, the installed bundle version, removal from available updates and the Updated Recently entry separately. Respect any Apple sign-in or confirmation. Do not reset caches, reinstall an older version or edit the store database to create a test case.

The [CommerceKit observer](../Latest/Platform/AppStore/AppStoreUpdateOperation.swift) must retain the package and receipt before returning from the callback. The files can disappear before the main actor runs. Keep the authenticated helper boundary and the standalone installer’s signature and rollback checks intact.

The private framework declarations were checked against [mas-cli revision 6c5032d](https://github.com/mas-cli/mas/tree/6c5032dc8da74668c407b76d02463eea20b732a5/Sources/PrivateFrameworks/include). A missing purchase response is valid. The `_Nullable_result` annotation preserves it across Swift’s async import. [App Store tests](../Tests/UpdateChecking/AppStoreUpdateCheckerTest.swift) exercise the bridge without downloading apps.
