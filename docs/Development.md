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

The [CommerceKit observer](../Latest/Platform/AppStore/AppStoreUpdateOperation.swift) must retain the package and receipt before returning from the callback. The files can disappear before the main actor runs. Keep the authenticated helper boundary and the standalone installer’s signature and rollback checks intact.

The private framework declarations were checked against [mas-cli revision 6c5032d](https://github.com/mas-cli/mas/tree/6c5032dc8da74668c407b76d02463eea20b732a5/Sources/PrivateFrameworks/include). A missing purchase response is valid. The `_Nullable_result` annotation preserves it across Swift’s async import. [App Store tests](../Tests/UpdateChecking/AppStoreUpdateCheckerTest.swift) exercise the bridge without downloading apps.
