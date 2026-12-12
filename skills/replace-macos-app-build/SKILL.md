---
name: replace-macos-app-build
description: Install a requested macOS build in /Applications, remove authorized duplicate build copies, and verify LaunchServices and Spotlight resolution.
---

# Replace a macOS app

Use only for an explicit installation or replacement request. Confirm the intended identity from the checkout and installed bundle. Stop on ambiguity or a bundle identifier mismatch. Other apps, Dock restarts and changes to Search Privacy require separate authorization.

## Ship the requested source

For Latest, replacement authorizes shipping relevant unshipped changes. For other projects, follow their release policy.

1. Check working changes, branch, remote, marketing version and notes. Compare with the latest published release for this fork and channel. Exclude drafts, unrelated prereleases and upstream tags. If the fork has no releases, fetch `origin/master` and use its version, notes and revision. A failed lookup leaves publication status unknown.
2. Compare versions numerically and inspect the source delta. Keep an already newer version. At the published version, bump once only for unshipped changes and update the notes. Reconcile a behind checkout first. Leave build numbering to the project.
3. Commit only relevant changes and push successfully before rebuilding. Reuse existing commits. Already published source needs no bump or commit. Stop on a failed push.

Build and verify the installed copy. Tests, audits, evaluations, benchmarks and visual comparisons require a separate request during replacement.

## Inventory and install

Use the [installer](scripts/replace_macos_app_build.sh) from the loaded skill directory. From Latest’s root, run the following inventory first. Review the exact paths and identifiers, then repeat without `--dry-run`.

```sh
<skill-folder>/scripts/replace_macos_app_build.sh --dry-run \
  --project Latest.xcodeproj --scheme Latest \
  --configuration Release --derived-data build/DerivedData \
  --app-name 'Latest Dev' --install-name 'Latest Dev' \
  --bundle-id com.max-langer.Latest.dev --artifact-name Latest \
  --code-signing YES --open
```

Use Debug only on request. Install in `/Applications`. Preserve unrelated work, reviewed baselines, logs and caches. A name, localized label, identifier prefix or Spotlight match alone never authorizes deletion.

- Limit cleanup to generated copies of the exact bundle ID in the current build tree and user DerivedData. Add `--cleanup-root` only for a relevant inactive worktree’s absolute build directory. Use `--cleanup-bundle-id` only for explicitly authorized variants.
- Use `--preserve-app` for a retained path and `--keep-build` only if requested. Never remove running products, symlinks or unidentified copies. Report unresolved stubs.
- Require complete bundle verification before removing the build source. A Debug launcher hash can stay unchanged while the implementation changes. Stop cleanup on discovery, build, identity or copy failure.

## Verify

Report the publication source, installed path, bundle ID, marketing and build versions, running executable path, cleanup and any remaining duplicates. Check LaunchServices and Spotlight for the installed path. Distinguish stale index entries from existing files. Empty results or failed startup leave verification incomplete. Use targeted registration or indexing and avoid global resets.

For installer code changes, run `bash -n scripts/replace_macos_app_build.sh` and `python3 scripts/test_replace_macos_app_build.py` in the skill directory using isolated fixtures. For an authorized skill release, commit and push the tracked changes, sync the complete folder to the selected install location and verify both copies match. A skill edit alone never authorizes replacing the app. Tooling changes alone need no app version bump.
