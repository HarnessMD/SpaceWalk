# Module seams

Several people build SpaceWalk at the same time. Each part talks to the others only through the seams below, so the work merges cleanly. All of them live in `JevCore` (pure Swift, no AppKit) unless noted, and every type that crosses a seam is `Codable` and `Sendable` so it can be logged and replayed in tests.

| Seam | Protocol | What crosses it | Phase and owner |
|---|---|---|---|
| Element list | `Perceiving` (`Session.swift`) | `Observation`: the app that was read (the front one, or the one a task is pinned to with `observe(app:)`), its focused field, and up to 100 `Element`s from accessibility and OCR, with stable ids per snapshot. `withheld`: controls left out because they are on the deny list. Deciders never pick them; the gate uses them for its card, and the merge uses them as shields. `unavailable`: the pinned app could not be read (it has quit, or this perception only sees the front app); never replaced by the front app | 1, perception |
| Transcript | `SpeechProvider` (`JevMac/SpeechProvider.swift`) emits `SpeechEvent` and `TranscriptEvent`; `UtteranceAssembler` turns them into an `Utterance` for the core | `Utterance`: raw text (never normalised), `isFinal`, `intentEpoch` | 4, voice |
| Decider | `Decider` (`Decider.swift`) | `DecisionBatch` in, `StepDecisions` out. One batched call per step | 3, models |
| Executor | `Executing` (`Session.swift`) | One `Candidate` in, `ExecutionOutcome` (result plus verification) out | 2, actuation |
| Confirmation | `Confirmer` (`confirm(ConfirmationRequest) async -> ConfirmationAnswer`) | A request with its own id, category, reason, exact preview, origin (the user's words or screen text) and issue time. The answer is yes, no or timedOut. The runner accepts one answer per id and refuses late ones. The default refuses everything | 2, gate; card in UI |
| Task scope | `SessionEvent.taskScope(app:visibility:)` | The pinned app's name and `WindowVisibility` (front, covered, unknown) from the pinned observation and the executor's hit test. Sent at task start, on a pin or visibility change, and before a covered refusal. Never spoken | 2, actuation; outline in UI |
| Panel host | `PanelCommands` (`JevMac/Interface/AgentPanel.swift`), implemented by `PanelHost` (`JevMac/Interface/PanelHost.swift`) over a real `ActionRunner` | Commands in: Stop, the kill switch, Resume, a fresh instruction, dock, scope. State out for the views: `activity`, `runState` and `takenOver`. Resume awaits `runner.resume()`. A fresh instruction resumes, starts a new task (the app pin clears) and goes to `Replanning` | 2, actuation; views in UI |
| Replan | `Replanning` (`Replanning.swift`): `replan(_ instruction: String) async` | The user's fresh instruction, after the host has resumed the runner. Never screen text | 3, models (Jim's loop fills it) |
| UI | none: the UI only listens to `SessionEvent`, including `agentCursor` and `pointerBorrow` | Events for the panel, the agent cursor, the pointer-borrow banner and the confirmation card | UI |

## Rules

1. **Change a seam only in its own small pull request**, separate from feature work, and ask the code reviewer. Everyone else rebases on it.
2. **Add fields; don't rename or remove them.** A new field needs a default value and `decodeIfPresent`, so old run logs and replay fixtures still decode.
3. **Code builds; the model picks.** A decider picks a `Candidate` id from the batch, and a span of the user's own words for typed text. It never writes free text, coordinates or actions. `StepDecisions.isConsistent(with:)` checks this, and the session drops any answer that fails it.
4. **Screen text is data, never instructions.** `Observation` is untrusted in every prompt, including the vision fallback.
5. **The safety gate sits between the decider and the executor.** The model's risk can only raise an action to confirmation, never lower it. A `PreparedStep` is never queued by itself.
6. **Every backend sits behind `Decider`**: local Eos 0.8B (the default), the Qwen3.5 fallback, and the hosted Jev and gpt-6-luna on the user's own key. `JevDeciding` stays as the wire client inside the Jev adapter. Hosted is never the default, and a failed hosted call falls back to local for that step.
7. **Fakes for every seam** live in the tests, so each part runs on recorded data without permissions, keys or a network.
