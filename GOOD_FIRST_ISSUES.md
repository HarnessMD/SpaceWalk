# Good first issues, by phase

Ideas for newcomers. A maintainer opens each one as a GitHub issue, labelled `good first issue`, when its phase starts. Phases are in [ROADMAP.md](ROADMAP.md).

## Phase 0 · Seed
- Write the step-by-step guide for running the app in a macOS virtual machine.
- Add a CI badge and a "pre-alpha, use a VM" banner to the README.
- Check that every file from jev-cua keeps its MIT notice, and list them in NOTICES.md.

## Phase 1 · Perception
- A small command-line tool that dumps one app's accessibility tree as JSON, for building test fixtures.
- Collect fixtures for 20 standard Mac screens (Finder, Mail, Safari, System Settings and others).
- Measure Apple Vision OCR (`.fast`) time per frame on your Mac model, and report the chip and RAM.
- List apps whose controls are missing from the accessibility tree.

## Phase 2 · Actuation
- Tests that check our own synthetic events are tagged, so they're never mistaken for the user's.
- The Esc-twice handler, including when a text field has focus.
- The agent's own cursor overlay (a visual design is in the wireframes).

## Phase 3 · Typed loop
- Write test tasks for the 50-task suite: one instruction, a start screen, and what "done" looks like.
- A latency harness that logs time per step to CSV.
- Benchmark a small decision model on an 8 GB M1 or M2 and report speed and memory.

## Phase 4 · Voice
- Record background-talk clips (TV, a call, other people) to test false triggers. Get everyone's consent.
- A push-to-talk indicator in the menu bar.

## Phase 5 · Vision fallback
- A set of screenshots where the right target is NOT in the accessibility tree, each with its correct click point.

## Phase 6 · Safety gate
- Write prompt-injection test pages: text that tries to make an agent send, delete or open something. (For the test set only. Please report real bypasses privately: see SECURITY.md.)
- Plain-language copy for the confirmation card ("This will send an email to…").

## Phase 7 · Streaming
- Test phrases where the user changes their mind mid-sentence ("Delete… no, archive it").
