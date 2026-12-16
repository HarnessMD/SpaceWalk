# Architecture (planned)

_Every speed and memory figure here is an estimate from published sources. None has been measured on our hardware yet; phase 3 of the [roadmap](ROADMAP.md) does that on a real 8 GB Mac._

## Building blocks

| Block | Job | Mac option |
|---|---|---|
| Screen capture | Low-frame-rate capture of the desktop; skips "blackout" apps you choose | ScreenCaptureKit |
| Accessibility tree | Every button, field and label as text | AXUIElement |
| Fast parse | Text in pixels | Apple Vision OCR (no screen-element detector in v1) |
| Voice | Speech to text on device, push to talk by default | Apple SpeechAnalyzer (macOS 26) |
| Actuation | Click, type, scroll, keys, with its own cursor | CGEvent |
| Shell | Menu bar app, overlay, stop button, confirmation card | SwiftUI and AppKit |

## Models (all swappable)

| Role | Local default | Bring your own key |
|---|---|---|
| Decision model (every step) | A small model on MLX at 4-bit: about 2 GB ("Balanced") or under 1 GB ("Tight"), picked automatically from memory pressure | TypeSafe's Jev decision model |
| Vision fallback (only when unsure) | The same model's vision part, or a small pointing model loaded on demand | Hosted vision models |

**One call, several answers.** Each step, a single decision call answers several questions at once: is this speech meant for me, which element, how risky is it, is the task done. Actions still run strictly one at a time, behind the safety gate.

**Why no screen-element detector in v1.** The accessibility tree plus OCR covers most controls in well-built Mac apps. Also, the small version of Microsoft's OmniParser detector is AGPL-3.0, which would not suit an MIT or Apache-licensed app. We'll add a detector only if tests show we need one.

## Safety
- A confirmation before send, delete, pay, post, sharing or settings changes. It can't be turned off.
- Moving the mouse, the stop button, a hotkey or Esc twice cancels every queued action.
- Screen text is data, never instructions (prompt-injection defence).
- Nothing leaves the Mac by default. Blackout apps are never captured. A local log of every action.
- Developed and tested in a macOS virtual machine. A basic safety gate exists from phase 2, before the agent can click anything important. Until phase 6, run builds only in a VM or on a spare Mac.
