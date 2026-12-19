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

`Sources/JevMac/FluidUseDecision2/` (`Decision2Manager.swift`, `Decision2ModelStore.swift`, `Decision2Types.swift`, `QwenBPETokenizer.swift`, `OrderedJSON.swift`) is adapted from [FluidInference/FluidUse](https://github.com/FluidInference/FluidUse) at commit [`b51f7ad`](https://github.com/FluidInference/FluidUse/tree/b51f7adfbade197f0a9c802e34ba8a98cd4ecbc9). Licensed under the Apache License, Version 2.0 ([https://www.apache.org/licenses/LICENSE-2.0](https://www.apache.org/licenses/LICENSE-2.0)). Full licence text: [LICENSES/FluidUse-Apache-2.0.txt](LICENSES/FluidUse-Apache-2.0.txt). Upstream `FluidInference/FluidUse` ships no Apache `NOTICE` file at commit `b51f7ad` (verified against the repository tree).

Changed here: replaced two `LayaModelStore` helper calls in `Decision2ModelStore.swift` with standalone `defaultCacheDirectory()`, `installedDirectory(for:cacheDirectory:)`, and `installDownloadedFile(_:at:)` helpers, and inlined `KevManager.compiled(_:)` plus added `warmSmallest()` and `planSummary(state:questions:)` in `Decision2Manager.swift`, so the runtime builds with zero third-party SwiftPM dependencies and fits 8 GB Macs.

## Decision 2.0 Core ML model weights (Apache-2.0, downloaded on demand)

Model weights are never committed to this repository; they are downloaded with per-file SHA-256 verification only from a consented onboarding step via `Decision2ModelStore`. Both pinned snapshots are released under the permissive Apache License, Version 2.0 ([https://www.apache.org/licenses/LICENSE-2.0](https://www.apache.org/licenses/LICENSE-2.0); full text in [LICENSES/FluidUse-Apache-2.0.txt](LICENSES/FluidUse-Apache-2.0.txt)):

- **Decision-2.0-Eos-0.8B (default local decider, 1.4 GB fp16):** [FluidInference/decision-2.0-eos-coreml](https://huggingface.co/FluidInference/decision-2.0-eos-coreml/tree/7bf832369ecdca988a2376e0212b65b0680163f0) at pinned revision `7bf832369ecdca988a2376e0212b65b0680163f0` (Core ML port of [vllm-sr/Decision-2.0-Eos-0.8B](https://huggingface.co/vllm-sr/Decision-2.0-Eos-0.8B), vLLM Semantic Router). Licence: Apache-2.0, declared in [README.md](https://huggingface.co/FluidInference/decision-2.0-eos-coreml/blob/7bf832369ecdca988a2376e0212b65b0680163f0/README.md).
- **Decision-2.0-Kai-0.6B (optional compact profile, 1.1 GB fp16):** [FluidInference/decision-2.0-kai-coreml](https://huggingface.co/FluidInference/decision-2.0-kai-coreml/tree/73344136ce1d0b68be69ebc5ad2c014ff868ea66) at pinned revision `73344136ce1d0b68be69ebc5ad2c014ff868ea66` (Core ML port of [vllm-sr/Decision-2.0-Kai-0.6B](https://huggingface.co/vllm-sr/Decision-2.0-Kai-0.6B), vLLM Semantic Router). Licence: Apache-2.0, declared in [README.md](https://huggingface.co/FluidInference/decision-2.0-kai-coreml/blob/73344136ce1d0b68be69ebc5ad2c014ff868ea66/README.md).

## Cuse and TipTour (MIT)

The click ranking in StepCandidates adapts the rare-word scoring idea from [Cuse](https://github.com/muneebkhan08/Cuse/blob/main/Cuse/Jev/JevGrounding.swift), derived from TipTour. Copyright 2026 Muneeb Khan (Cuse), portions 2026 Milind Soni (TipTour) and 2025 Farza (Clicky). [MIT licence](LICENSES/Cuse-MIT.txt).

## Spacedive (MIT)

`Sources/JevCore/Live/Brain/` follows [abuzar0013/spacedive](https://github.com/abuzar0013/spacedive) at commit [`0190333`](https://github.com/abuzar0013/spacedive/tree/01903331d21f0cc3815e046718e47863a84d8f06) for the Gemini Live message shapes (`LiveClient`), the order in which a batch of tool calls is run and answered, and the table of how long the screen rests after each action (`Agent`). Copyright (c) 2026 Abuzar Akhtar. Full licence text: [LICENSES/Spacedive-MIT.txt](LICENSES/Spacedive-MIT.txt).

## Open Skydive (MIT or Apache-2.0, used under MIT)

`Sources/JevCore/Live/Brain/OpenAIWire.swift` follows [rikinshah787/open-skydive](https://github.com/rikinshah787/open-skydive) at commit [`0793688`](https://github.com/rikinshah787/open-skydive/tree/079368875624da78feb16c1e210181566b34ca36) for when `response.create` may be sent, and `BrainTools.swift` for clicking by name with the label read up to its first comma. Copyright (c) 2026 The Open Skydive contributors. Full licence text: [LICENSES/Open-Skydive-MIT.txt](LICENSES/Open-Skydive-MIT.txt).
