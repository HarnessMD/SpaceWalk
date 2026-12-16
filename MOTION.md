# SpaceWalk motion

- Place the panel above the active window, centred at the top. Keep Stop in the top right. Change the scope, text and safety controls immediately. Never animate an approval into the path of a pending click.
- Draw the violet SpaceWalk pointer in a separate, nonactivating, mouse-transparent overlay. Pass local points from the top left. Move to each new target in 240 ms with cubic Bézier (0.2, 0, 0.2, 1). The ring marks the target. Motion is feedback only and never triggers an action.
- On takeover, supply the last observed position and discard pending movement. Immediately replace the moving layer with an amber ring and a pause label. The panel stays paused until explicit Resume. Stop removes the cursor immediately.
- During push to talk, ease microphone bars to the latest amplitude over 80 ms (ease out). No idle loop. Expose the microphone state and transcript as text.
- With Reduce Motion, snap to the current target and show a static waveform. Keep labels, ring, contrast and timing of safety decisions unchanged. A confirmation uses whole seconds, never an animated progress bar.

The shell owns overlay windows, global shortcuts, draft retention, microphone lifetime, cancellation and the actual gate. Render only redacted, trusted display values. Never treat a view disappearing as approval.
