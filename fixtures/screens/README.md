# Recorded screens

Windows of stock macOS apps, each saved as an accessibility tree (`.tree.json`) and a picture (`.png`, one pixel per point). `scripts/record-fixtures.sh` recorded them on a clean GitHub-hosted Mac, through the `Record screen fixtures` workflow, so they hold no one's personal data.

See what SpaceWalk makes of them. No permissions needed:

```bash
scripts/jev-cua perceive --fixtures fixtures/screens
```

**Never add a recording of your own Mac.** The files hold everything the window shows.

The pictures show Apple's software and are here only as test data. They are not covered by this repository's licence.
