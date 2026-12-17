# Try SpaceWalk

SpaceWalk always opens as a **dry run** on a normal Mac. It reads your screen, picks each step and shows you what it would do. It doesn't click, type or open anything unless you turn on [Live actions](#live-actions-on-this-mac).

This is a first demo. It has passed automated tests, but nobody has tried it on many real screens yet. The local model is small and will sometimes pick the wrong step. Those are the cases we want to hear about.

## Build and open it

You need a Mac with Apple silicon, macOS 26, and Xcode 26 or the Command Line Tools. Keep a few gigabytes free for the build, plus about 1.4 GB for the local model.

```
scripts/bundle.sh
open dist/SpaceWalk.app
```

`bundle.sh` signs the app with your Developer ID certificate if your keychain has one. If not, it uses a temporary signature, and macOS asks for the permissions again after every build.

To try the latest main again later, run `scripts/dev.sh` from this folder while it is on `main`. It quits SpaceWalk, pulls main, rebuilds and signs the app the same way, opens it, and prints one line. It refuses below 3 GB free.

SpaceWalk has no Dock icon. Look for the panel and the menu bar icon. Closing the panel doesn't quit SpaceWalk: the indicator at the top of the screen stays, and you can still talk to it. Use the menu bar icon to open the panel again (**Show panel**) or to quit (**Quit SpaceWalk**).

The panel first offers **Set up**, which downloads the local model (Eos, about 1.4 GB) once. If you already have the model files, add this line to a `.env` file in the project folder (the app reads no other) before you open the app, with the path to the folder that contains `decision-2.0-eos-coreml`:

```
SPACEWALK_MODELS_DIR="/path/to/models"
```

The first start can take a few minutes while your Mac prepares the model.

## Permissions

Turn these on in System Settings > Privacy & Security.

| Permission | Why | When |
|---|---|---|
| Accessibility | To read the buttons and fields in the app you're using. Without it, SpaceWalk can't plan anything. | macOS asks at the first start. Then quit SpaceWalk and open it again. |
| Microphone | To hear you while you hold the talk key. | macOS asks the first time you hold the key. Not needed for typing. |
| Speech Recognition | To turn your speech into text on this Mac. | Same as Microphone. |
| Input Monitoring | To notice when you take over the mouse or keyboard. | Only for live actions. A dry run doesn't need it. |
| Screen Recording | To tell private windows apart in a browser whose menus aren't in English. Without it, SpaceWalk reads nothing from that browser. No pictures of your screen are taken. | Optional. Add SpaceWalk to the list yourself. |

## Five things to try

Click into the app first, so that it's in front. Then type the request in the panel, or hold ⌃⇧Space (Control-Shift-Space), say it, and let go.

1. **Open an app.** In any app: "open Safari". It should show "Open Safari" and stop there.
2. **Click something.** In Notes: "click New Note". The agent cursor should move to that button.
3. **Type.** In TextEdit, with an empty document open: "type buy milk and eggs". It should show the words and where they would go.
4. **Search.** In Safari: "search YouTube for lo-fi music".
5. **Be asked.** In Mail, with a draft open: "click Send". A card should ask you first. In a dry run, Yes only shows the step, and nothing is sent. No stops the request.

Each request ends with a list, such as "Dry run, nothing was sent. 1. Open Safari."

To stop a request, press Stop in the panel, say "stop" while you hold the talk key, or push the mouse into the top-left corner of the screen.

**When something goes wrong**, note what you asked, which app was in front, what it showed and what you expected, then [open an issue](https://github.com/HarnessMD/SpaceWalk/issues). Issues are public, so leave out anything private.

## What doesn't work yet

- **Long tasks in a dry run.** Nothing really happens, so the next screen never appears. SpaceWalk stops after a step that would leave the screen, such as opening an app.
- **Things it can only see as a picture**, such as a canvas, a game or some web pages. It reads only what apps describe as text.
- **Always-on listening.** Keep "Hold ⌃⇧Space to talk" on in the menu. With it off, speech takes an older path that needs a hosted model and your own key.
- **Working in an app behind another one.** This hasn't been proven on a real Mac yet.

## Privacy

With the local model and hold-to-talk, your words and what's on your screen stay on this Mac. The `runs` folder in the project keeps a log of each session, which can include what you said or typed. Delete it whenever you like, and check it before you share it.

## Live actions on this Mac

To let SpaceWalk click, type and open apps for real, click **Turn On Live Actions…** at the top of the panel, or choose **Live actions** in its menu bar menu, and confirm. It needs Accessibility and Input Monitoring. Stay at the Mac and watch: the model sometimes picks the wrong step.

- **You can see it's on:** LIVE shows in the menu bar and at the top of the screen, and the panel has a red line.
- **To stop it**, press Esc twice or click **Stop** in the panel. Clicking, typing or scrolling in the app it's using pauses it. Moving the mouse doesn't.
- **It still asks** before steps that could do harm, and it doesn't click or type in blocked apps, such as Terminal, Mail and password managers.
- **To turn it off**, choose **Live actions** again. It also turns off when the screen locks, the Mac sleeps or you switch users. It's off every time SpaceWalk starts, and no setting or file can turn it on.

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
