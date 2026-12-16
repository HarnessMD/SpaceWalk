# Third-party notices

Code or model weights taken from other projects are listed here with their licence and copyright notice.

## jev-cua (MIT)

`Sources/`, `Tests/`, `fixtures/`, `Resources/`, `scripts/`, `Package.swift` and `.env.example` started as a copy of [edgeteamio/jev-cua](https://github.com/edgeteamio/jev-cua) at commit [`0f484bb`](https://github.com/edgeteamio/jev-cua/tree/0f484bb3adecc09bfbec20f099514572f3a16981). Copyright (c) 2026 EdgeTeam LLC. Full licence text: [LICENSES/jev-cua-MIT.txt](LICENSES/jev-cua-MIT.txt).

Changed here: the bundle identifier and the build scripts. Left out: its README, AGENTS.md, design plan (`NEW_COMBINED_PLAN.md`, which some code comments mention), cached model answers, demo script and signing-identity script. All are at the link above.

### Projects jev-cua ported code from

jev-cua credits these in its own [NOTICES.md](https://github.com/edgeteamio/jev-cua/blob/0f484bb3adecc09bfbec20f099514572f3a16981/NOTICES.md). The same MIT licence terms apply to each.

- [moritzkremb/jev-voice-browser](https://github.com/moritzkremb/jev-voice-browser), Copyright (c) 2026 Moritz Kremb: question criteria shape, policy gate order, utterance continuation, span extraction.
- [awlevin/typesafe-computer-use](https://github.com/awlevin/typesafe-computer-use), Copyright (c) 2026 Aaron Levin: accessibility walk pruning, accessibility helpers, row mates for duplicated labels.
- [trycua/cua](https://github.com/trycua/cua), Copyright (c) 2025 Cua AI, Inc.: role tables, adopted labels, factorized gates.
- [savka777/jev-use](https://github.com/savka777/jev-use), Copyright (c) 2026 Savva Bojko: the menu bar as an action surface, spoken repetition counts, `AXSelectedText` insertion, the AXPress-then-shortcut fallback.

It also follows the AVAudioConverter usage in Apple's WWDC25 SpeechAnalyzer sample (`BufferConverter` in `Sources/JevMac/AudioInput.swift`).

## Screen recordings

`fixtures/screens/` holds pictures and accessibility trees of Apple's macOS apps, recorded as test data. Apple owns the software they show, and they are not covered by this repository's licence.

## FluidUse Decision 2.0 Core ML runtime (Apache-2.0)

`Sources/JevMac/FluidUseDecision2/` (`Decision2Manager.swift`, `Decision2ModelStore.swift`, `Decision2Types.swift`, `QwenBPETokenizer.swift`, `OrderedJSON.swift`) is adapted from [FluidInference/FluidUse](https://github.com/FluidInference/FluidUse) at commit [`b51f7ad`](https://github.com/FluidInference/FluidUse/tree/b51f7adfbade197f0a9c802e34ba8a98cd4ecbc9). Licensed under the Apache License, Version 2.0. Full licence text: [LICENSES/FluidUse-Apache-2.0.txt](LICENSES/FluidUse-Apache-2.0.txt).

Changed here: replaced two `LayaModelStore` helper calls in `Decision2ModelStore.swift` with standalone `defaultCacheDirectory()`, `installedDirectory(for:cacheDirectory:)`, and `installDownloadedFile(_:at:)` helpers, and inlined `KevManager.compiled(_:)` as `Decision2Manager.compiled(_:)` in `Decision2Manager.swift`, so the runtime builds with zero third-party SwiftPM dependencies.
