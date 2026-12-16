# Security policy

## Status
This project is **pre-alpha**. Only the `main` branch is supported. Do not run builds on a Mac you rely on; use a virtual machine or a spare Mac (see the [README](README.md)).

## Reporting a vulnerability
**Please report privately**, never in a public issue, pull request or the stream chat:
- Use GitHub's private vulnerability reporting: [Report a vulnerability](https://github.com/harnessmd/SpaceWalk/security/advisories/new).

Please include what you found, how to reproduce it, the commit you tested, and the impact. We'll reply as soon as we can. This is a small project, so please be patient. We'll credit you in the fix unless you'd rather not be named.

## What we especially want to hear about
- Any way to make the agent act **without your confirmation**, or to get around the safety gate.
- **Prompt injection:** text on screen or on a web page that makes the agent follow it.
- Anything that sends **screen images, screen text, audio or keys** off the Mac when the user hasn't chosen a cloud model.
- Take-over or stop failing: an action that still runs after you move the mouse or press Esc twice.
- Local ports, files or processes that another program could use to control the agent or read the screen.
