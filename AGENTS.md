# Latest

For reviews, report findings without editing. Preserve unrelated changes. See [README](README.md) for commands.

- Default to one agent. Start substantial independent investigations with one read-only agent, at most two for distinct questions. Use fresh context and medium effort for self-contained work. No further delegation. Keep implementation and validation local. Never share Xcode build products between concurrent jobs.
- Use `./script/test.sh --background` for routine validation. Window and input tests take focus. Leave them to CI unless the user opts in locally. Compare visual changes on the same host and performance on the same hardware and workload. Keep experimental output in `build/`.
- Only explicit release or replacement requests authorize those skills and actions. Replacement includes shipping relevant unshipped changes under the [replacement procedure](skills/replace-macos-app-build/SKILL.md). Verify the installed version and running path. Run additional checks during replacement only on request.
