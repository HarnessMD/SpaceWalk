# SpaceWalk motion

- Anchor the panel to the screen’s top centre for the task. Keep it in place across app switches. Follow header drags and dock left, centre or right. The host moves it clear of an obscured target before any action. Keep Stop at top right and outline the visible scope in violet. Never move an approval under a pending click.
- Use a nonactivating, click-through cursor surface in local top-left points. Host the optional Clear control in its own small interactive region. The shell keeps the confirmation card nonactivating and routes double Escape even during text editing.
- Travel along a dashed quadratic arc with smoothstep easing (3t² − 2t³), 600 ms per screen width, minimum 100 ms. The executor waits for arrival and at least 250 ms of visible target ring before acting. If travel must be skipped, show the ring first and keep the dwell. Only a reported click produces the 300 ms ripple. Animation never initiates an action.
- Sample CursorFlight.position(at:reduceMotion:) at takeover before dropping the flight. Immediately freeze there with the outlined amber ring and pause label. Discard queued actions. Resume only on explicit request. Stop removes the cursor.
- Show the app, reason, expected duration and takeover instruction in the panel at least one second before any real-pointer event. Announce it to VoiceOver. Outline the real pointer throughout. Any user movement ends borrowing and pauses immediately.
- While listening, ease microphone bars to the latest amplitude over 80 ms (ease out). No idle loop. Keep the live transcript visible above any reversible step.
- Reduce Motion fades in at the target over 100 ms without travel or ripple. Keep live levels without interpolation. Preserve the dwell, labels and decision deadlines. The solid panel supports Reduce Transparency.

The shell owns windows, shortcuts, microphone lifetime, cancellation and policy enforcement. Display redacted values. A view disappearing never constitutes approval.
