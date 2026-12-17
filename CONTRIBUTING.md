# Contributing

Thanks for helping. This project is built in the open, live on stream, by one person working with a team of AI agents, and contributors are welcome from day one.

## Before anything else: safety
This app is designed to control a Mac's mouse and keyboard. **Run development builds only in a macOS virtual machine or on a spare Mac** with nothing important signed in, until the full safety gate is done (phase 6 in the [roadmap](ROADMAP.md)).

## Where to start
- Pick a task from [GOOD_FIRST_ISSUES.md](GOOD_FIRST_ISSUES.md) for the current phase, or an issue labelled `good first issue`.
- Comment on the issue before you start, so two people don't do the same work.
- Not ready to code? Ideas, test results and data help just as much. Use the issue templates.

## Development setup
You need a Mac with Apple silicon, macOS 26, and either Xcode 26 or the Command Line Tools (`xcode-select --install`). There are no third-party packages.

```bash
scripts/build.sh   # build
scripts/test.sh    # run the unit tests: no permissions, keys or network needed
```

The tests are safe on any Mac. Running the app itself is not: it acts for real. Use a VM or a spare Mac, and open development builds with `open dist/SpaceWalk.app --args --dry-run`. The VM guide is still to be written, and is a good first issue.

## Pull requests
- One PR per feature or fix, small and about one thing. Link the issue. No stacked PRs.
- CI must pass. It builds and runs the existing tests on a macOS 26 runner. A docs-only change skips it.
- **Merging:** rebase on `main` just before you merge, then squash-merge your own PR as soon as CI is green. Nobody can merge past a failing required check, admins included.
- **Safety PRs:** label the PR `safety` if it touches the executor or event posting, the safety gate or locked list, take-over or the kill switch, keys or the Keychain, screen frames or private windows, the microphone, or anything that sends data off the Mac. A `safety` PR waits for a maintainer's written OK on the PR before it merges.
- `Sources/jev-cua/Commands/Run.swift` and the app shell have one owner. Say so on the issue before you change them.
- **Licences:** only bring in code or model weights under permissive licences (MIT, Apache-2.0, BSD). No GPL or AGPL, and nothing without a licence. Check model weights too: some models are AGPL even when the repo around them is MIT. Keep the original notice, and add a line to NOTICES.md.
- **Privacy:** don't add telemetry. Nothing may leave the Mac by default.
- AI-assisted contributions are welcome. You're responsible for what you submit, so review it and test it.

## Security
Never report a vulnerability in a public issue or PR. See [SECURITY.md](SECURITY.md).

## Conduct
Everyone taking part follows the [Code of Conduct](CODE_OF_CONDUCT.md).
