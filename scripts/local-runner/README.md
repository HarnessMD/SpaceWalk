# The maintainer's Mac as a CI runner

CI's macOS job runs on the maintainer's Mac when it is free, and on GitHub's `macos-26` when it is busy, off, asleep or short of disk. The `Pick runner` job in `.github/workflows/ci.yml` decides, and its log says why.

- **Who can use it:** only pushes and pull requests from branches of this repository. A pull request from a fork always runs on GitHub's Macs, and its workflows need a maintainer's approval first. Nothing here uses `pull_request_target`.
- **One job at a time.** The runner is registered with the label `spacewalk-local` and takes one job. The job takes the shared build lock (`lock.sh`), and afterwards it deletes `.build` and releases the lock. While anyone holds the lock, new jobs go to GitHub. If a job ends without releasing it, for example because it was cancelled while it waited, a guard started by `lock.sh` does within seconds. A restart of the Mac ends the guard too: then remove a lock whose owner starts with `ci-runner` by hand.
- **Disk:** with under 6 GB free on `/System/Volumes/Data`, `watch.sh` reports `lowdisk` and jobs go to GitHub.

## On the Mac
- The runner lives in `~/actions-runner` and runs as a launchd user agent: no sudo.
- A copy of `watch.sh` at `~/actions-runner/watch.sh` runs every minute as a second launchd user agent (`io.github.harnessmd.spacewalk.runner-watch`), and sets the repo variable `LOCAL_RUNNER`.
- The runner's `~/actions-runner/.env` sets `SPACEWALK_BUILD_LOCK` to the shared lock's folder.

To stop it, run `~/actions-runner/svc.sh stop` and `launchctl bootout gui/$(id -u)/io.github.harnessmd.spacewalk.runner-watch`. Jobs then go to GitHub within 3 minutes.
