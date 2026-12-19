# Voice recovery coverage

History lives in one panel session and holds up to 50 steps. Manual input between steps is allowed. Input during a reversal can stop it. A missing snapshot leaves a gap that undo reports and skips. A changed target stops the batch.

| Action | How SpaceWalk reverses it | When it cannot |
| --- | --- | --- |
| Type, fill, dictate, paste or cut | Use the app’s enabled Edit menu on the same focused field with the same text fingerprint | Secure, unreadable, changed or unfocused field, or missing menu command |
| Scroll | Restore the saved scrollbar value. Without a writable bar send the opposite distance, Page Up or Down, Home or End and say “Done, not checked.” | Target changed, readable position changed since dispatch, or no movement recorded on a readable bar. Opposite keys can overshoot |
| Move or rename in Finder | Follow a selected file by descriptor and move it back with an exclusive rename. Otherwise check the Finder Undo title | Occupied destination, replaced file, cross-volume move or missing selection and no matching menu |
| Switch app or window, hide | Activate the previous app and raise the original window | Window missing or current window changed |
| Launch app | Ask the launched app to quit | Additional windows, edited window, changed target or uncertain launch |
| Switch tabs | Select the saved tab | Tab unavailable or changed current page |
| Open tab, window, sheet or menu | Close the identified tab or window, or send Escape to the same transient control | Changed target, edited window, only tab or missing close control |
| Close browser tab or window | Request the browser’s most recently closed item | Browser history unavailable or target changed. The browser controls what reopens |
| Close document window | Reopen the saved local document in its app, otherwise explain and continue the batch | No usable file URL, missing document or window context changed |
| Navigate in place, back or forward | Request the opposite browser history direction | Different tab, window or page, or no recognized navigation |
| Tile, center, minimize or full screen | Restore saved geometry or window state | State changed or inaccessible |
| Volume, mute, appearance, brightness and supported Control Center settings | Check current value against the recorded result before restoring the previous value | Missing readback, unsupported control or changed setting |
| Send, pay, publish or unsupported action | Explain and skip | No safe inverse |
| More | Repeat one remembered scroll or volume action through the normal runner | No eligible action |
| Show that again | Redisplay the last nonfailure answer from the loop | No answer in this session |
| Try again | Retry the last eligible failed request from a fresh observation | Possible irreversible action, including a send, payment, deletion, click or submission |
| Carry on | Run only unstarted clauses of a stopped local or split request | No known tail. A single in-flight action and unobserved streamed plan steps cannot be resumed safely |

Synthetic checks cover the decision rules and temporary file operations. Actual app menus, accessibility trees, spoken input and device settings require live verification.
