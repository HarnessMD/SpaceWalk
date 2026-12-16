# Executor: acting on the screen (phase 2)

Code: `Sources/JevCore/Actuation/` (gate, runner, events), `Sources/JevMac/Actuation/` (tagged CGEvents, input monitor, agent cursor).

## Order of a step
1. Observe, then judge with the locked-list gate on the fresh screen.
2. If the gate says confirm, ask through `Confirmer`, with one answer per request id and a 30 s deadline.
3. After a Yes, observe and judge again. A new reason refuses the step.
4. The interruption check comes after the safety decision (Freefall B2).
5. Act in the background first, with accessibility actions only (AXPress). A posted click would go to whatever window is on top at that point.
6. The real pointer is used only in Drive mode, after a borrowing notice of at least 1 s. Just before the first event, the click point is hit-tested. The point is checked before the cursor flies and again just before the first event. If another app's window covers it, nothing is posted, the agent cursor gets no position (only a label naming the app, "Click Export in Notes"), and the refusal is "I can't click Export while Notes is behind another window. Bring Notes to the front, then ask again." With Drive off the same sentence replaces the "Look here" offer, and nothing is shown. Any other element under the point is refused in one sentence, "<why>, so nothing was clicked.", where the reason never names the point, the target or screen text ("The click would land on something else, so nothing was clicked."); the label found goes to the notes. The label keeps " in <app>" inside the 40-character cap, and an unnamed app is "the app". A background press is hit-tested too, for display only: AXPress acts on the element, so a covered target is still pressed, but the cursor gets no position and the app-named label (an unreadable point counts as covered).

Element references: in the app the runner's perception is `LiveElements` (JevMac), and the sink comes from `LiveElements.sink()`. The sink resolves an element id only in the snapshot the runner last observed, the one the gate judged. An id that snapshot no longer holds resolves to nothing, so the press fails and the hit test reads unreadable: refused, never guessed. Keys and text go to the observed app's process.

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

### The task's app is pinned (Pam's guard)
Element ids are per-walk indices, so a task keeps to one app:
- The first step of a task pins its app (`beginTask()` starts a new one). `taskApp` is the pinned app. It is nil before the pin, and while an app SpaceWalk opened is waiting to be pinned, so the loop then reads the front app.
- The pin moves only after a step that opens an app (open app, open a site, new note), and only to that app. Menu commands, scrolls and going back keep it.
- **Background mode** reads the task's app with `observe(app: taskApp)` (#63), even when the user works in another app, and keys go to its process. Another app in front is not a takeover. If the task's app can't be read (it has quit, or the perception sees only the front app), or the reading is of another app, the step is refused with "I can't read Notes right now, so nothing was done." Nothing is sent to another app.
- **Drive mode** needs the task's app in front. Another app in front at a later step is a takeover: "You switched to Mail, so SpaceWalk stopped working in Notes."
- A menu command may bring a background task app to the front. That is our own activation (the grace for delegated steps), not a takeover.
- A step built from a candidate also refuses if the fresh element's role or text differs from the element it was decided on.

Rule in code: `InputObservation.cancels(targetApp:pointerBorrowed:)`. Tests: `ActionRunnerTests` (takeover rule section).

## Pause, stop and resume (wireframe 04)

- A takeover pauses the runner ("You took over."), and the kill switch or Stop stops it ("Stopped."). Either way the queue is cancelled, and every later step is refused with "SpaceWalk is paused, so nothing was done." or "SpaceWalk was stopped, so nothing was done."
- `ActionRunner.resume()` is the only way back. It also runs `beginTask()`, so the app pin is cleared.
- `PanelHost` (JevMac) implements the panel's `PanelCommands` over the runner. Resume calls `resume()`, then `Replanning.continueTask()` to plan from a fresh observation. Stop and `kill()` call `stop()`.
- The runner sends `taskScope(app:visibility:)`: at task start, when the pin moves, from the hit test (front, covered, or unknown when the point can't be read), and again just before a Drive-off covered refusal. The host keeps it, the agent cursor's last state, and the last refusal or failure sentence (`notice`) for the views.
- A fresh instruction (`submit`) calls `resume()` and `beginTask()`, then hands the text to the `Replanning` hook (phase 3). That starts a fresh task after a takeover or a stop.
- The host shows `.paused(step:reason:)` with the runner's notice, or `.stopped(count:)`. It reads the runner's state after every takeover or stop event, including the kill switch the runner sees itself.
