# corn-control

## Language

- Everything in the repository is in **English**: code, comments, docs, README.
- **Commit messages are in English** too. This overrides the Polish rule in the `commit-polish` skill; the rest of that workflow still applies (conventional commits, a body with bullets for non-trivial changes, explicit approval before committing and pushing).

## Private data

- Private material goes only to `notes/`, which is gitignored: the owner's personal setup, and anything about other blocking apps (feature comparisons, how they work inside, reverse-engineering findings). Public docs, the README and commit messages don't name or describe other apps. Test fixtures use synthetic data.

## Layout

- `CornCore/`: Swift package with the shared logic and the `cornctl` CLI. Run `swift test` there.
- `project.yml`: XcodeGen spec for the app, agent and daemon. Run `xcodegen generate` (the `.xcodeproj` is not committed).
- `corn-control-macos.sh`: the current DNS filter installer. Keep its path: the README's curl one-liner points to it.
- The Arch Linux script lives on the `linux` branch.
- Design: `docs/architecture.md`; feature spec: `docs/features.md`.
