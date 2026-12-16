# SpaceWalk

**An open-source, local-first Mac agent you can talk to.** You say or type what you want; it reads your screen and does it, or shows you how. It is designed to run on your Mac, fit an 8 GB Mac, and send nothing off your machine unless you choose a cloud model.

> **Status: pre-alpha.** We're building it in the open, live on stream, starting from these docs. Code lands here as it's written. Expect things to be missing, broken and changing.

> ⚠️ **Do not run early builds on your main Mac.** This app is designed to control your mouse and keyboard, and it needs Screen Recording and Accessibility permission. Until the full safety gate is done (phase 6 in the [roadmap](ROADMAP.md)), run it only in a macOS virtual machine or on a spare Mac with nothing important signed in.

## Follow and contribute
- ⭐ **Star or watch** this repo to follow the build.
- 📺 **Built live on stream.** The link will be added here.
- 🛠 **Help build it:** start with [CONTRIBUTING.md](CONTRIBUTING.md) and the [good first issues](GOOD_FIRST_ISSUES.md) for the current phase.
- 🔒 **Found a security problem?** Please report it privately, as [SECURITY.md](SECURITY.md) explains, not in a public issue.

## Why

In December 2026 OpenAI launched Skydive, a computer-use mode in the ChatGPT Mac app. It watches a live video of your screen and controls the mouse and keyboard for you. It's Mac-only and needs a Pro or Business Premium plan.

This project explores a different default:
- **Local first.** The default models run on your Mac. If you bring your own key for a cloud model, only screen *text* goes out, plus one frame when the vision fallback is needed.
- **Text first.** macOS already describes every button and field as text (the accessibility tree). We read that, plus Apple's on-device text recognition. Pixels are the fallback, not the default.
- **Small enough for an 8 GB Mac.** The default decision model is about 1–2 GB.
- **Every model is swappable.** Use the local default or bring your own key.

_This project is not affiliated with OpenAI. "Skydive" is OpenAI's product name and is used here only to describe what we compare against._

## How it works (planned)

Every step:
1. **Sense:** screen capture at 1–2 frames a second, the accessibility tree, Apple Vision OCR and your voice (push to talk by default).
2. **Understand:** everything is merged into one list of elements. Screen text is treated as untrusted data, never as instructions.
3. **Decide:** a small local model picks **one** action, with a confidence score. If it isn't sure, one frame goes to a vision model.
4. **Check:** a safety gate asks you before anything that sends, deletes, pays or posts. It can't be switched off.
5. **Act:** it clicks or types with its own cursor. Move your mouse or press Esc twice, and every queued step is cancelled.

More detail: [ARCHITECTURE.md](ARCHITECTURE.md). The plan, phase by phase: [ROADMAP.md](ROADMAP.md). What we decided and why: [BUILD-LOG.md](BUILD-LOG.md).

## Credits
The plan (not yet final) is to start from the code of [jev-cua](https://github.com/edgeteamio/jev-cua) (MIT), keeping its licence notice and credits. Code taken from other open-source projects keeps its licence and is credited in NOTICES.md.

## Licence
MIT. See [LICENSE](LICENSE).
