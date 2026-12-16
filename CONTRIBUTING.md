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

The tests are safe on any Mac. Running the app itself is not: use a VM or a spare Mac. The VM guide is still to be written, and is a good first issue.

## Pull requests
- Keep them small and about one thing. Link the issue.
- Add or update tests. CI must pass.
- **Merging:** a maintainer merges once CI is green and a maintainer has written an LGTM on the PR. No approving review is required. Authors don't merge their own PRs. PRs are squash-merged in dependency order, and a stacked PR is retargeted to `main` when its base merges.
- **Safety-critical code** (the safety gate, the executor that clicks and types, take-over and stop, anything that sends data off the Mac) needs a maintainer's review and a test that shows the safe behaviour.
- **Licences:** only bring in code or model weights under permissive licences (MIT, Apache-2.0, BSD). No GPL or AGPL, and nothing without a licence. Check model weights too: some models are AGPL even when the repo around them is MIT. Keep the original notice, and add a line to NOTICES.md.
- **Privacy:** don't add telemetry. Nothing may leave the Mac by default.
- AI-assisted contributions are welcome. You're responsible for what you submit, so review it and test it.

## Security
Never report a vulnerability in a public issue or PR. See [SECURITY.md](SECURITY.md).

## Conduct
Everyone taking part follows the [Code of Conduct](CODE_OF_CONDUCT.md).
