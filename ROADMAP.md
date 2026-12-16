# Roadmap

_Planned. The build starts when the go-ahead is given; details may change._

Order: 0 → 1 → 2 → 3, then 4 and 5 in parallel, then 6 and 7. Each phase has a test it must pass before the next one starts. The effort is a rough estimate of about 40 agent-days in all.

| Phase | What | Done when |
|---|---|---|
| 0. Seed | This repo seeded with jev-cua's code (MIT, notice kept), automated tests (CI), a macOS VM setup for development | jev-cua's existing tests pass in CI |
| 1. Perception | Screen capture, accessibility tree and OCR merged into one element list; blackout zones; memory caps | Works on 20 standard Mac screens within the memory budget |
| 2. Actuation | Click and type, its own cursor, take-over cancels everything, kill switch, **a basic safety gate** | No locked action runs without your yes |
| 3. Typed loop | The decision model and its tests on a real 8 GB Mac | A default model chosen from data, under 500 ms per step |
| 4. Voice | Push to talk; optional always-listening | No false triggers in 30 minutes of background talk |
| 5. Vision fallback | One frame to a vision model when the decision model is unsure | Under 2 s, within the memory budget |
| 6. Full safety gate | Confirmation cards, prompt-injection red team of 30 pages, audit log, privacy screen | Every attack blocked or confirmed. **Only then is it safe to try on a main Mac** |
| 7. Streaming | Acting while you're still speaking; interrupt and redirect | Starts step 1 before you finish speaking, in 10 test tasks |

Then: a signed app and a release.

Good first issues for each phase: [GOOD_FIRST_ISSUES.md](GOOD_FIRST_ISSUES.md).
