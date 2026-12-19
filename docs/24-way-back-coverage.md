# Voice recovery coverage

History lives in one panel session and holds up to 50 steps. Manual input between steps is allowed. Input during a reversal can stop it. A missing snapshot, irreversible step or changed target stops the batch. History never skips the newest step to find an older one.

| Action | How SpaceWalk reverses it | When it cannot |
| --- | --- | --- |
| Never mind, nevermind, cancel or stop | Cancel immediately, including during Always on | Never closes a window or the panel |
| Always on follow-ups | Name SpaceWalk or speak while a request runs or within 10 seconds of completion | Unnamed follow-ups such as “back”, “close”, “more”, “try again”, “put it back” and “that’s wrong” are ignored outside that window. Undo, redo, go back and stop retain their usual rules |
| Plain Undo | Use the front app’s Undo when there is no history, manual input followed the last step, or another app is in front. Otherwise check only the newest step | With the same app and no manual input, an unavailable step or changed target stops Undo. Interrupted requests and batches never fall through to app Undo |
| Go back | In a browser request one page back regardless of history. Elsewhere reverse only a matching latest app or tab switch, including returning from a launch. Otherwise use the app’s Back workflow | Browser input requires a safe focused window. Other apps may lack a Back command |
| Late window or page title | Recheck after 300 ms, then every 150 ms through 750 ms. Accept two matching snapshots in the same app | Manual input, changed app, replaced window or tab, unsafe screen, or a new action prevents refresh |
| Type, fill, dictate, paste or cut | Use the app’s enabled Edit menu on the same focused field with the same text fingerprint | Secure, unreadable, changed or unfocused field, or missing menu command |
| Scroll | Restore the saved scrollbar value. For short or page scrolls only, an opposite distance or page key can substitute and reports “Done, not checked.” | Top, bottom and end jumps require a readable matching scrollbar and successful exact restoration. A changed target or position, or no measured movement, stops undo. Approximate distances can overshoot |
| Move or rename in Finder | Follow a selected file by descriptor and move it back with an exclusive rename. Otherwise check the Finder Undo title | Occupied destination, replaced file, cross-volume move or missing selection and no matching menu |
| Switch app or window, hide | Activate the previous app and raise the original window | Window missing or current window changed |
| Launch app | Ask the launched app to quit | Additional windows, edited window, changed target or uncertain launch |
| Switch tabs | Select the saved tab | Tab unavailable or changed current page |
| Open tab, window, sheet or menu | Close the identified tab or window, or send Escape to the same transient control | Changed target, edited window, only tab or missing close control |
| Close browser tab or window | Request the browser’s most recently closed item | Browser history unavailable or target changed. The browser controls what reopens |
| Close document window | Reopen the saved local document in its app, otherwise explain and stop the batch | No usable file URL, missing document or window context changed |
| Navigate in place, back or forward | Request the opposite browser history direction | Different tab, window or page, or no recognized navigation |
| Tile, center, minimize or full screen | Restore saved geometry or window state | State changed or inaccessible |
| Volume, mute, appearance, brightness and supported Control Center settings | Check current value against the recorded result before restoring the previous value | Missing readback, unsupported control or changed setting |
| Send, pay, publish or unsupported action | Explain and stop | No safe inverse |
| More | Repeat one remembered scroll or volume action through the normal runner | No eligible action |
| Show that again | Redisplay the last nonfailure answer from the loop | No answer in this session |
| Try again | Retry the latest eligible failed request from a fresh observation. “Not checked” and skipped results cannot be retried. Starting another request clears the previous failure | Refuse after attempted typing, dictation, filling or pasting, or possible irreversible actions such as sending, payment, deletion, clicking or submission |
| Carry on | Run only unstarted clauses of the latest stopped local or split request. Starting another request clears the old remainder | No known tail, “Not checked” or skipped result. A single in-flight action and unobserved streamed plan steps cannot be resumed safely |

The two branch-specific test files were removed per review. The revised rules have been reviewed in source. Actual app menus, accessibility trees, spoken input and device settings require live verification.
