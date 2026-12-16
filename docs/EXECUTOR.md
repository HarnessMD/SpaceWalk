# Executor: acting on the screen (phase 2)

Code: `Sources/JevCore/Actuation/` (gate, runner, events), `Sources/JevMac/Actuation/` (tagged CGEvents, input monitor, agent cursor).

## Order of a step
1. Observe, then judge with the locked-list gate on the fresh screen.
2. If the gate says confirm, ask through `Confirmer`, with one answer per request id and a 30 s deadline.
3. After a Yes, observe and judge again. A new reason refuses the step.
4. The interruption check comes after the safety decision (Freefall B2).
5. Act in the background first (AXPress, then a click posted to the app). The real pointer is used only in Drive mode, after a borrowing notice of at least 1 s.

## Takeover (god, 2026-12-16, adopting Pam's rule)
- **Drive mode, while the pointer is borrowed:** any user input cancels.
- **Background mode:**
  - Mouse moves never cancel.
  - A click, key, modifier or scroll cancels only when it goes to the agent's target app (by pid).
  - The target app coming to the front because of the user (Cmd-Tab, a Dock click) also cancels.
  - An app the agent activated itself is not a takeover: activations during a delegated step and for 1 s after it are ignored.
  - If the target app or the input's app is unknown, it cancels.
- **Esc twice and the kill-switch hotkey** (ctrl+opt+cmd+period) stop everything in every mode.
- **A takeover** cancels every queued step and pauses. Nothing resumes by itself; only `resume()` does.

Rule in code: `InputObservation.cancels(targetApp:pointerBorrowed:)`. Tests: `ActionRunnerTests` (takeover rule section).
