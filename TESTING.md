# Try SpaceWalk

Once you finish its setup, SpaceWalk **acts for real**. By default you hold Control+Fn to talk, then it clicks, types and opens apps. To only see what it would do, open it as a **dry run**:

```
open dist/SpaceWalk.app --args --dry-run
```

Use the dry run for development and automated runs. `SPACEWALK_DRY_RUN=1` in the environment does the same.

This is a first demo. It has passed automated tests, but nobody has tried it on many real screens yet. The local model is small and will sometimes pick the wrong step. Those are the cases we want to hear about.

## Build and open it

You need a Mac with Apple silicon, macOS 26, and Xcode 26 or the Command Line Tools. Keep a few gigabytes free for the build, plus about 1.4 GB for the local model.

```
scripts/bundle.sh
open dist/SpaceWalk.app
```

`bundle.sh` signs the app with your Developer ID certificate if your keychain has one. If not, it uses a temporary signature, and macOS asks for the permissions again after every build.

To try the latest main again later, run `scripts/dev.sh` from this folder while it is on `main`. It quits SpaceWalk, pulls main, rebuilds and signs the app the same way, opens it as a dry run, and prints one line. Add `--live` to open it the normal way. It refuses below 3 GB free.

SpaceWalk has no Dock icon. Look for the panel and the menu bar icon. Closing the panel doesn't quit SpaceWalk: the indicator at the top of the screen stays, and you can still talk to it. Use the menu bar icon to open the panel again (**Show panel**) or to quit (**Quit SpaceWalk**).

The last setup step asks what decides for you: Jev, with your own key, which is faster, or the local model (Eos), which is free and downloads about 1.4 GB once. If you already have the model files, add this line to a `.env` file in the project folder (the app reads no other) before you open the app, with the path to the folder that contains `decision-2.0-eos-coreml`:

```
SPACEWALK_MODELS_DIR="/path/to/models"
```

The first start can take a few minutes while your Mac prepares the model.

## Permissions

SpaceWalk asks for these four when it opens, one button each, and doesn't work until all are on. If you switch one off later, it stops and asks again.

| Permission | Why |
|---|---|
| Microphone | To hear you. |
| Speech Recognition | To turn your speech into text on this Mac. |
| Accessibility | To read buttons and fields, click and type for you, and notice when you take over. |
| Screen Recording | To tell private windows apart in a browser whose menus aren't in English, and later to read text that apps only draw as a picture. macOS may need SpaceWalk to open again after you turn it on. |

## Five things to try

These describe a dry run. Click into the app first, so that it's in front. Then type the request in the panel, or hold Control+Fn, say it, and let go.

Hover over the notch and open the mode menu. Off returns to hold-to-talk. Listening keeps the microphone open. Always on also watches the front window and shows an eye. Control+Fn+Space switches Always on and off. Check that the shortcut works without changing the input source or opening the emoji picker. On a private window or secure field, check for a paused eye. Mute or switch Off to clear recent text. Always on keeps up to two minutes of text in memory. A request that refers back can include up to 20 lines with the screen data sent to your selected model.

In hands-free modes SpaceWalk takes only what starts like a command ("open Safari") or with its name ("SpaceWalk, …"). After you stop it or take over, only its name starts it again.

1. **Open an app.** In any app: "open Safari". It should show "Open Safari" and stop there.
2. **Click something.** In Notes: "click New Note". The agent cursor should move to that button.
3. **Type.** In TextEdit, with an empty document open: "type buy milk and eggs". It should show the words and where they would go.
4. **Search.** In Safari: "search YouTube for lo-fi music".
5. **Be asked.** In Mail, with a draft open: "click Send". A card should ask you first. In a dry run, Yes only shows the step, and nothing is sent. No stops the request.

Each request ends with a list, such as "Dry run, nothing was sent. 1. Open Safari."

To stop a request, press Stop in the panel, say "stop", or push the mouse into the top-left corner of the screen.

**When something goes wrong**, note what you asked, which app was in front, what it showed and what you expected, then [open an issue](https://github.com/HarnessMD/SpaceWalk/issues). Issues are public, so leave out anything private.

## What doesn't work yet

- **Long tasks in a dry run.** Nothing really happens, so the next screen never appears. SpaceWalk stops after a step that would leave the screen, such as opening an app.
- **Things it can only see as a picture**, such as a canvas, a game or some web pages. It reads only what apps describe as text.
- **Telling you apart from the room.** Another person, or a video playing aloud, can also say something that starts like a command. Mute SpaceWalk in the menu bar or choose Off in the notch.
- **Working in an app behind another one.** This hasn't been proven on a real Mac yet.

## Privacy

Speech becomes text on this Mac, and audio never leaves it. What isn't a request is dropped at once and never logged. With the local model, your requests and what's on your screen stay on this Mac too. With Jev or another hosted model, each request and the text of the window you're using go to that provider. The `runs` folder in the project keeps a log of each session, which can include what you said or typed. Delete it whenever you like, and check it before you share it.

## Live actions on this Mac

After setup, live actions are on each time you open SpaceWalk. Stay at the Mac and watch: the model sometimes picks the wrong step.

- **You can see it's on:** LIVE shows in the menu bar and at the top of the screen, and the panel has a red line.
- **To stop it**, say "stop", press Esc twice or click **Stop** in the panel. Clicking, typing or scrolling in the app it's using pauses it. Moving the mouse doesn't.
- **It still asks** before steps that could do harm, and it doesn't click or type in blocked apps, such as Terminal, Mail and password managers.
- **To turn it off**, choose **Live actions** in its menu bar menu. It stays off until you turn it on again. When the screen locks, the Mac sleeps or you switch users, it stops and the microphone closes until you're back.
- **A run started from a terminal** (`SpaceWalk run --panel`) is a dry run until you turn it on in the menu.

## Live input in a virtual machine

In a virtual machine SpaceWalk can also start live, without the menu, when both of these are true:

1. macOS reports that it's running in a virtual machine.
2. `SPACEWALK_LIVE_INPUT` is set to `vm-only`.

On a normal Mac, the second one changes nothing: it's still a dry run.

Use a macOS 26 virtual machine with nothing important signed in. Build SpaceWalk there, turn on Accessibility and Input Monitoring for it, then start it like this:

```
open --env SPACEWALK_LIVE_INPUT=vm-only dist/SpaceWalk.app
```

Without Input Monitoring, the panel doesn't open, because SpaceWalk couldn't notice you taking over. To stop it, press Esc twice. Clicking, typing or scrolling in the app it's using pauses it. Moving the mouse doesn't.

We haven't yet tested live input on many apps, or the local model's speed in a virtual machine.
