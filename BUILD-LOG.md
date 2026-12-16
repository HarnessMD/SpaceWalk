# Build log

_Public log of what was decided and found. Times are UTC. Every figure marked "estimate" is unmeasured until the tests in the [roadmap](ROADMAP.md)._

### 2026-12-15 · Research
- The goal is an open-source alternative to OpenAI's Skydive, launched 2026-12-14 as a computer-use mode in the ChatGPT Mac app.
- We listed Skydive's features from OpenAI's own pages and the press, with a source for each and a confidence rating.
- We catalogued 38 open-source repos; 13 were built as Skydive alternatives within about a day of its launch.
- We compared the models those projects use, including small "decision models" that answer typed questions about a screen in a fraction of a second.
- A UX teardown found that the hardest design problem is who owns the mouse pointer.

### 2026-12-16 · Direction
- We considered forking an existing open-source project and decided against it. Instead the project follows a local-first, text-first architecture sized for an 8 GB Mac ([ARCHITECTURE.md](ARCHITECTURE.md)).
- We checked 42 open-source repos against that design. None fits the whole of it, so we'll build our own Swift app, planned to start from the code of jev-cua (MIT).
- There will be no screen-element detector in v1. The small version of Microsoft's OmniParser detector is AGPL-3.0, and the accessibility tree plus OCR should cover most controls.
- The decision model uses two memory profiles: about 2 GB or under 1 GB (estimates).
- We designed a "parallel decider": one call answers several questions per step, while actions run one at a time behind the safety gate.
- The plan has 7 phases with test gates ([ROADMAP.md](ROADMAP.md)).
- Everything is open source from day one, in this one public repo: the docs first, then the code as it's built. Contributors are welcome from the start. Early builds should run only in a VM or on a spare Mac until the full safety gate is done.

### 2026-12-16 · The name
- The project is called **SpaceWalk**: one public, MIT-licensed repo, open to contributors from day one.
- Phase 0: the repo is seeded with jev-cua's Swift code. Its 135 unit tests pass on an 8 GB M1 Mac with macOS 26.0.1, without changes to the tests.
