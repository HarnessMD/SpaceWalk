import AppKit
import Foundation
import JevCore

/// One handler per action with its fallback and its cheapest trustworthy verification (plan
/// section 11). Serialized by being an actor. Fallbacks run only after a verified failure,
/// never on a missing acknowledgement.
public actor MacExecutor: Executing {
    public enum Mode: Sendable { case live, dryRun }
    /// `.dryRun` whenever `LiveInput` does not allow acting, whatever was asked for.
    public nonisolated var mode: Mode { liveAllowed ?? LiveInput.isAllowed() ? asked : .dryRun }
    private nonisolated let asked: Mode
    /// nil asks `LiveInput` at every step.
    private nonisolated let liveAllowed: Bool?
    private let writer: ComposeWriter?
    private let log: RunLog?
    private let resolver: (any ElementResolving)?

    public init(mode: Mode = .live, log: RunLog? = nil, resolver: (any ElementResolving)? = nil, liveAllowed: Bool? = nil, writer: ComposeWriter? = nil) {
        self.writer = writer
        self.asked = mode; self.liveAllowed = liveAllowed; self.log = log; self.resolver = resolver
    }

    public func execute(_ candidate: Candidate, observation: Observation) async -> ExecutionOutcome {
        let t0 = Mono.now()
        if mode == .dryRun {
            return outcome(candidate, t0, .acknowledged, "dry run: not executed", .unknown, .none, "dry run", "")
        }
        guard candidate.repeats > 1, candidate.action.repeatable else { return await performOnce(candidate, t0, observation: observation) }
        // A spoken count: the action runs that many times, each verified on its own, and stops at
        // the first failure. The report says how many of the asked-for runs happened.
        var last: ExecutionOutcome? = nil
        var performed = 0
        for i in 0..<candidate.repeats {
            if i > 0 {
                try? await Task.sleep(for: .milliseconds(Config.repeatGapMs))
                if mode == .dryRun { break }   // switched off meanwhile
            }
            let o = await performOnce(candidate, Mono.now(), observation: observation)
            last = o
            if o.result.status == .failed || o.verification.outcome == .failed { break }
            performed += 1
        }
        guard var o = last else { return outcome(candidate, t0, .failed, "nothing performed", .failed, .none, "", "") }
        o.result.detail = "\(o.result.detail); performed \(performed) of \(candidate.repeats)"
        o.result.tookMs = (Mono.now() - t0) * 1000
        if performed < candidate.repeats, o.verification.outcome == .verified {
            o.verification.outcome = .unknown
            o.verification.nextStep = "observe again"
        }
        return o
    }

    private func performOnce(_ candidate: Candidate, _ t0: TimeInterval, observation: Observation) async -> ExecutionOutcome {
        // The panel sends ordinary input through ActionRunner. The direct executor
        // and delegated browser/edit commands need the same focus check.
        switch candidate.action {
        case .clickElement, .typeText, .pressEnter, .pressEscape, .workflow, .systemWorkflow(.cut), .systemWorkflow(.plain):
            guard await prepareInput(candidate, on: observation), mode == .live, !Task.isCancelled else {
                return outcome(candidate, t0, .failed, "Couldn’t focus the target window.", .failed, .frontmostApp, "", "re-observe")
            }
        default: break
        }
        // Precondition recheck: the app the candidate was built against must still be frontmost
        // for actions that target its focused field.
        if case .typeText = candidate.action, candidate.targetElementId == nil {
            let now = Apps.frontmost()
            if now.bundleId != observation.app.bundleId {
                return outcome(candidate, t0, .failed, "frontmost app changed before typing", .failed, .frontmostApp, "app \(now.name)", "re-observe")
            }
            guard let field = now.pid > 0 ? AX.focusedField(pid: now.pid) : nil, !field.secure, field.role == observation.focusedField?.role else {
                return outcome(candidate, t0, .failed, "focused field changed before typing", .failed, .fieldValue, "no matching field", "re-observe")
            }
        }
        // Keys and scrolls go to whatever is in front, so the same recheck: a Return decided for
        // Notes reached another app when focus moved mid-run (sessions run 2026-09-28T12-42-41Z).
        switch candidate.action {
        case .pressEnter, .pressEscape, .scroll:
            let now = Apps.frontmost()
            if now.bundleId != observation.app.bundleId {
                return outcome(candidate, t0, .failed, "frontmost app changed before the key", .failed, .frontmostApp, "app \(now.name)", "re-observe")
            }
        default: break
        }
        switch candidate.action {
        case .workflow(let flow):
            do {
                let task = try BrowserEditTask(flow, on: observation, enabled: { self.mode == .live })
                let evidence = try await task.perform(flow)
                switch flow {
                case .newTab, .cycle, .number, .title, .reopen, .close:
                    // The next input acquires its own focus in prepareInput.
                    await (resolver as? MacPerception)?.changedWindow()
                default: break
                }
                return outcome(candidate, t0, .acknowledged, "Done.", .verified, evidence, flow.id, "")
            } catch let input as UncheckedInput {
                await (resolver as? MacPerception)?.changedWindow()
                var result = outcome(candidate, t0, .acknowledged, "Not checked.", .unknown, .snapshotDiff, "", "")
                result.destination = input.destination
                return result
            } catch {
                let reason = error as? WorkflowFailure ?? WorkflowFailure("interrupted", "The action was interrupted.")
                RequestTimeline.current?.note(why: flow.id + ":" + reason.token)
                return outcome(candidate, t0, .failed, reason.detail, .failed, .none, "", "")
            }
        case .pim(.compose(let plan)):
            do {
                try await ComposeTask.perform(plan, screen: observation, writer: writer, enabled: { self.mode == .live })
                return outcome(candidate, t0, .acknowledged, "Done.", .verified, .fieldValue, plan.id, "")
            } catch is UncheckedInput {
                return outcome(candidate, t0, .acknowledged, "Not checked.", .unknown, .none, "", "")
            } catch {
                let detail = (error as? WritingError)?.message ?? (error as? PIMFailure)?.detail ?? WritingError.service.message
                return outcome(candidate, t0, .failed, detail, .failed, .none, "", "")
            }
        case .pim(let flow):
            do {
                let task = PIMTask(workflow: flow, origin: observation.app, enabled: { self.mode == .live })
                let evidence = try await task.perform()
                return outcome(candidate, t0, .acknowledged, "Done.", .verified, evidence, flow.id, "")
            } catch is UncheckedInput {
                return outcome(candidate, t0, .acknowledged, "Not checked.", .unknown, .none, "", "")
            } catch {
                let failure = error as? PIMFailure ?? PIMFailure("interrupted", "The action was interrupted.")
                RequestTimeline.current?.note(why: flow.id + ":" + failure.token)
                return outcome(candidate, t0, .failed, failure.detail, .failed, .none, "", "")
            }
        case .systemWorkflow(let flow):
            do {
                guard !observation.unavailable, observation.app.bundleId != Config.lockScreenBundleId,
                      flow == .lock || (!observation.blackedOut && observation.focusedField?.secure != true) else {
                    throw SystemFailure("protected", "This screen is protected.")
                }
                let task = SystemTask(app: observation.app, enabled: { self.mode == .live })
                let detail = try await task.perform(flow)
                return outcome(candidate, t0, .acknowledged, detail, .verified, .snapshotDiff, flow.id, "")
            } catch is UncheckedInput {
                return outcome(candidate, t0, .acknowledged, "Not checked.", .unknown, .snapshotDiff, "", "")
            } catch {
                let reason = error as? SystemFailure ?? SystemFailure("interrupted", "The action was interrupted.")
                RequestTimeline.current?.note(why: flow.id + ":" + reason.token)
                return outcome(candidate, t0, .failed, reason.detail, .failed, .none, "", "")
            }
        case .appleMusicSearch(let query):
            guard let term = query.addingPercentEncoding(withAllowedCharacters: .alphanumerics), !term.isEmpty,
                  let url = URL(string: "music://music.apple.com/search?term=" + term),
                  let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Music"),
                  await Apps.open(url: url, inAppAt: app) else {
                return outcome(candidate, t0, .failed, "Could not search Music", .failed, .none, "", "")
            }
            return outcome(candidate, t0, .acknowledged, "Requested Music search", .unknown, .none, "", "")
        case .spotifySearch(let query):
            if let control = candidate.spotifyControl {
                if control == .nowPlayingPlay || control == .nowPlayingPause {
                    guard NowPlaying.send(play: control == .nowPlayingPlay) else {
                        return outcome(candidate, t0, .failed, "Playback control unavailable", .failed, .none, "", "")
                    }
                    return outcome(candidate, t0, .acknowledged, "Playback command accepted", .verified, .none, "", "")
                }
                guard await SpotifyAutomation.send(control) else {
                    return outcome(candidate, t0, .failed, "Spotify control unavailable", .failed, .none, "", "")
                }
                return outcome(candidate, t0, .acknowledged, "Spotify accepted the command", .verified, .none, "", "")
            }
            let id = Config.spotifyID
            guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
                  !encoded.isEmpty, let url = URL(string: "spotify:search:" + encoded),
                  let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id),
                  await Apps.open(url: url, inAppAt: app) else {
                return outcome(candidate, t0, .failed, "Could not search Spotify", .failed, .none, "", "")
            }
            return outcome(candidate, t0, .acknowledged, "Requested Spotify search", .unknown, .none, "", "Look for the top result")
        case .openFolder(let name):
            guard let url = FinderPlaces.url(name), !Task.isCancelled, mode == .live,
                  await Apps.open(url: url, inAppAt: nil) else {
                return outcome(candidate, t0, .failed, "Could not open the Finder location", .failed, .none, "", "")
            }
            return outcome(candidate, t0, .acknowledged, "Opened in Finder", .verified, .none, "Finder location accepted", "")
        case .openFile(let query, let imagesOnly):
            let files = await LocalDocuments.matches(query, imagesOnly: imagesOnly, options: candidate.documentOptions)
            guard let file = files.first, !Task.isCancelled, mode == .live else {
                return outcome(candidate, t0, .failed, "No matching document or image found", .failed, .none, "", "")
            }
            if candidate.documentOptions?.reveal == true || (files.count > 1 && LocalDocuments.rank(file, term: query) == 0) {
                NSWorkspace.shared.activateFileViewerSelecting(files)
                return outcome(candidate, t0, .acknowledged, "Revealed matches in Finder", .verified, .none, "Requested Finder selection", "")
            }
            guard LocalDocuments.safe(file, home: FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath(), imagesOnly: imagesOnly, options: candidate.documentOptions),
                  await Apps.open(url: file, inAppAt: nil) else {
                return outcome(candidate, t0, .failed, "Could not open the document", .failed, .none, "", "")
            }
            return outcome(candidate, t0, .acknowledged, "Opened the document", .verified, .none, "Default app accepted the file", "")
        case .openApp(let bundleId, let name): return await openApp(candidate, t0, bundleId: bundleId, name: name)
        case .closeApp(let id, let name): return await closeApp(candidate, t0, id, name)
        case .newNote: return await newNote(candidate, t0)
        case .typeText(let text, let placement):
            if let target = candidate.targetElementId { return await typeInto(candidate, t0, text: text, placement: placement, elementId: target, observation: observation) }
            return await typeText(candidate, t0, text: text, placement: placement, observation: observation)
        case .webSearch(let url, let query, let site):
            if ["youtube", "google"].contains(site), let address = URL(string: url) {
                return await siteSearch(candidate, t0, address)
            }
            return await openURL(candidate, t0, url: url, expectHost: nil, expectQuery: query)
        case .openSite(let url, _): return await openURL(candidate, t0, url: url, expectHost: URL(string: url)?.host, expectQuery: nil)
        case .takePhoto: return await takePhoto(candidate, t0)
        case .pressEnter: return await key(candidate, t0, Keys.returnKey, name: "Return")
        case .pressEscape: return await key(candidate, t0, Keys.escapeKey, name: "Escape")
        case .scroll(let dir, let amount): return await scroll(candidate, t0, direction: dir, amount: amount)
        case .goBack: return await goBack(candidate, t0)
        case .clickElement(let id): return await clickElement(candidate, t0, elementId: id, observation: observation)
        case .menuItem(_, let path): return await menuItem(candidate, t0, path: path, observation: observation)
        }
    }

    /// Presses a menu-bar command found again by its path at press time (menus can change since
    /// the observation). Evidence that it ran: the focused window, focused element, window count,
    /// or the focused value changed, or the item's own enabled state flipped (Save after saving,
    /// Undo after undoing).
    private func menuItem(_ c: Candidate, _ t0: TimeInterval, path: String, observation: Observation) async -> ExecutionOutcome {
        let app = Apps.frontmost()
        guard app.bundleId == observation.app.bundleId else {
            return outcome(c, t0, .failed, "frontmost app changed before the menu command", .failed, .frontmostApp, "app \(app.name)", "re-observe")
        }
        let parts = path.components(separatedBy: " › ")
        guard let item = MenuBar.item(pid: app.pid, path: parts) else {
            return outcome(c, t0, .failed, "menu item '\(path)' not found", .failed, .snapshotDiff, "", "re-observe")
        }
        guard AX.bool(item, kAXEnabledAttribute) ?? true else {
            return outcome(c, t0, .failed, "menu item '\(path)' is disabled", .failed, .snapshotDiff, "disabled", "")
        }
        let ax = AX.app(app.pid)
        let windowBefore = AX.focusedWindow(ax)
        let focusBefore = AX.element(ax, kAXFocusedUIElementAttribute)
        let countBefore = AX.windowCount(pid: app.pid)
        let valueBefore = AX.focusedValue(pid: app.pid)
        let selectionBefore = focusBefore.flatMap(AX.selectedRange)
        // The tab strip is found once (a bounded search) and its children polled after the press.
        let strip = Browser.isBrowser(app.bundleId) ? AX.tabStrip(pid: app.pid) : nil
        let tabsBefore = strip.map { AX.tabCount(strip: $0) }
        func change() -> String? {
            if AX.windowCount(pid: app.pid) != countBefore { return "window count \(countBefore) -> \(AX.windowCount(pid: app.pid))" }
            if let strip, let tb = tabsBefore, AX.tabCount(strip: strip) != tb { return "tab count \(tb) -> \(AX.tabCount(strip: strip))" }
            if let f = focusBefore, let s = AX.selectedRange(f), let sb = selectionBefore, s.location != sb.location || s.length != sb.length { return "selection \(sb.location)..<\(sb.location + sb.length) -> \(s.location)..<\(s.location + s.length)" }
            if let w = AX.focusedWindow(ax), let wb = windowBefore, !CFEqual(w, wb) { return "focused window changed" }
            if let f = AX.element(ax, kAXFocusedUIElementAttribute), let fb = focusBefore, !CFEqual(f, fb) { return "focus moved" }
            if AX.focusedValue(pid: app.pid) != valueBefore { return "focused value changed" }
            if Apps.frontmost().pid != app.pid { return "app changed" }
            if let again = MenuBar.item(pid: app.pid, path: parts), (AX.bool(again, kAXEnabledAttribute) ?? true) == false { return "'\(parts.last ?? path)' is now disabled" }
            return nil
        }
        // AXPress first (exact, no key state to get wrong); the item's own shortcut only when the
        // press is refused. An accepted press that shows nothing is an unknown outcome, and sending
        // the shortcut then repeats it: File › Close Tab twice closes two tabs, or the window with
        // the last one. Silence is no proof: in a window of many tabs the strip's count stayed at
        // 18 through a verified close (2026-09-29), and from a New Tab page nothing else moves.
        // The shortcut rescued none of the silent presses it followed in the run logs.
        var how = "pressed '\(path)'"
        if AX.press(item) {
            if let changed = await waitFor(timeoutMs: 1500, change) { return outcome(c, t0, .acknowledged, how, .verified, .snapshotDiff, changed, "") }
        } else if let key = AX.menuShortcut(item) {
            // Through the HID tap, not posted to the pid: Chrome drops app-level accelerators
            // posted to its process (as it drops posted scroll wheels). The app is frontmost, checked above,
            // but SpaceWalk's panel may have the keyboard: then only the app's process gets the keys.
            Keys.press(key.keyCode, flags: key.flags, pid: Apps.keyboardIsOurs ? app.pid : nil)
            how = "'\(path)' via \(key.label)"
            if let changed = await waitFor(timeoutMs: 1500, change) { return outcome(c, t0, .acknowledged, how, .verified, .snapshotDiff, changed, "") }
        } else {
            return outcome(c, t0, .failed, "press refused and no shortcut", .failed, .snapshotDiff, "", "re-observe")
        }
        // Nothing changed: in Chrome, first rule out the profile picker, which takes every new-tab
        // and close-tab while it is open, and say so instead of "no observable change".
        if Browser.isBrowser(app.bundleId), Browser.profilePickerOpen(pid: app.pid) {
            return outcome(c, t0, .failed, Browser.profilePickerDetail, .failed, .snapshotDiff, "profile picker window open", "close Chrome's profile picker")
        }
        return outcome(c, t0, .acknowledged, how, .unknown, .snapshotDiff, "no observable change", "observe again")
    }

    // MARK: Handlers

    /// Launches or activates and waits for the app to be frontmost. A cold launch gets
    /// `Config.coldLaunchWaitMs`; an already-running app `Config.activateWaitMs`.
    private func bringToFront(bundleId: String, name: String) async -> (app: AppIdentity?, wasRunning: Bool, accepted: Bool) {
        let wasRunning = !bundleId.isEmpty && Apps.running(bundleId: bundleId) != nil
        guard await Apps.activate(bundleId: bundleId, name: name) else { return (nil, wasRunning, false) }
        let front = await waitFor(timeoutMs: wasRunning ? Config.activateWaitMs : Config.coldLaunchWaitMs) { () -> AppIdentity? in
            let f = Apps.frontmost()
            return (!bundleId.isEmpty ? f.bundleId == bundleId : f.name.caseInsensitiveCompare(name) == .orderedSame) ? f : nil
        }
        return (front, wasRunning, true)
    }

    private func closeApp(_ c: Candidate, _ start: TimeInterval, _ id: String, _ name: String) async -> ExecutionOutcome {
        guard StepCandidates.mayClose(id) else {
            return outcome(c, start, .failed, "SpaceWalk can't close \(name).", .failed, .none, "Protected app", "")
        }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: id)
        guard !running.isEmpty else {
            return outcome(c, start, .failed, "\(name) isn't open.", .failed, .none, "Not running", "")
        }
        guard running.count == 1, let app = running.first,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              app.activationPolicy == .regular, !Task.isCancelled, mode == .live, app.terminate() else {
            return outcome(c, start, .failed, "I couldn’t find one running copy of \(name) that I can quit.", .failed, .none, "No single eligible running app", "")
        }
        while Mono.now() - start < 3, !Task.isCancelled {
            if app.isTerminated && NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty {
                return outcome(c, start, .acknowledged, "Quit \(name)", .verified, .none, "App exited", "")
            }
            if let window = AX.focusedWindow(AX.app(app.processIdentifier)),
               AX.bool(window, "AXModal") == true || AX.children(window).contains(where: { AX.string($0, "AXRole") == "AXSheet" }) {
                break
            }
            try? await Task.sleep(for: .milliseconds(80))
        }
        let message = "\(name) is still open. Check for a prompt about unsaved work."
        return outcome(c, start, .failed, message, .unknown, .none, message, "Wait for the user")
    }

    private func prepareInput(_ candidate: Candidate, on seen: Observation) async -> Bool {
        guard !seen.unavailable, !seen.blackedOut, seen.focusedField?.secure != true,
              !Config.denyApps.contains(seen.app.bundleId) else { return false }
        let prior = await (resolver as? MacPerception)?.focus(in: seen.snapshotId)
        switch candidate.action {
        case .workflow(.button), .workflow(.link):
            // Do not steer focus away from the address bar just to press a page button.
            if let window = prior?.window ?? AX.element(AX.app(seen.app.pid), kAXFocusedWindowAttribute),
               InputFocus.canPressPage(window, app: seen.app) { return true }
            // One bounded attempt to restore the observed window. No key is posted.
            return await InputFocus.acquire(seen.app, prior: prior, page: false,
                                            enabled: { self.mode == .live }) != nil
        default: break
        }
        var target: ElementRef?
        if let id = candidate.targetElementId {
            target = await resolver?.resolve(elementId: id, snapshotId: seen.snapshotId)
            guard let target, !target.element.secure else { return false }
        }
        let page: Bool
        switch candidate.action {
        case .workflow(.visit), .workflow(.newTab): page = false
        default: page = true
        }
        guard let focus = await InputFocus.acquire(seen.app, prior: prior, target: target, page: page,
                                                   enabled: { self.mode == .live }) else { return false }
        switch candidate.action {
        case .typeText, .workflow(.type), .workflow(.dictate), .workflow(.paste), .workflow(.undo), .workflow(.selectAll),
             .systemWorkflow(.cut), .systemWorkflow(.plain):
            return target != nil || prior == nil || focus.keyboard == prior?.keyboard
        default: return true
        }
    }

    private func openApp(_ c: Candidate, _ t0: TimeInterval, bundleId: String, name: String) async -> ExecutionOutcome {
        let before = Apps.frontmost()
        let (front, wasRunning, accepted) = await bringToFront(bundleId: bundleId, name: name)
        if let front {
            // Frontmost proves activation. Keyboard readiness belongs to the next input.
            await (resolver as? MacPerception)?.changedWindow()
            return outcome(c, t0, .acknowledged, wasRunning ? "activated" : "launched", .verified, .frontmostApp, front.name, "")
        }
        if Apps.url(bundleId: bundleId, name: name) == nil {
            return outcome(c, t0, .failed, "could not find \(name)", .failed, .frontmostApp, before.name, "check the app exists")
        }
        guard accepted else {
            return outcome(c, t0, .failed, "Couldn’t open the app.", .failed, .frontmostApp, "", "")
        }
        await (resolver as? MacPerception)?.changedWindow()
        var result = outcome(c, t0, .acknowledged, "activation requested", .unknown, .frontmostApp, Apps.frontmost().name, "observe again")
        result.destination = DestinationCheck { deadline in
            let app = Apps.frontmost()
            guard bundleId.isEmpty ? app.name.caseInsensitiveCompare(name) == .orderedSame : app.bundleId == bundleId else { return false }
            return await InputFocus.acquire(app, page: false, settling: true, enabled: {
                self.mode == .live && Mono.now() < deadline && Apps.frontmost().isSame(as: app)
            }) != nil
        }
        return result
    }

    /// Rows in the note list of the focused Notes window: the biggest outline, table, or list
    /// that is not the Folders sidebar (which is described as such).
    private func listRowCount(pid: pid_t) -> Int? {
        guard let win = AX.focusedWindow(AX.app(pid)) else { return nil }
        var best: Int?
        var queue: [(AXUIElement, Int)] = [(win, 0)]
        var visited = 0
        while !queue.isEmpty, visited < 300 {
            let (el, depth) = queue.removeFirst()
            visited += 1
            let role = AX.string(el, kAXRoleAttribute) ?? ""
            if role == kAXOutlineRole || role == kAXTableRole || role == kAXListRole {
                let desc = (AX.string(el, kAXDescriptionAttribute) ?? AX.string(el, kAXTitleAttribute) ?? "").lowercased()
                if !desc.contains("folder") {
                    let rows = (AX.attr(el, kAXRowsAttribute) as? [AXUIElement])?.count ?? AX.children(el).filter { AX.string($0, kAXRoleAttribute) == kAXRowRole }.count
                    best = max(best ?? 0, rows)
                }
                continue   // rows are not walked
            }
            if depth < 8, role != kAXMenuBarRole { for c in AX.children(el) { queue.append((c, depth + 1)) } }
        }
        return best
    }

    private func newNote(_ c: Candidate, _ t0: TimeInterval) async -> ExecutionOutcome {
        guard let notes = await bringToFront(bundleId: "com.apple.Notes", name: "Notes").app else {
            return outcome(c, t0, .failed, "Notes did not come to the front", .failed, .frontmostApp, Apps.frontmost().name, "")
        }
        // Notes opens its window a beat after it becomes frontmost on a cold launch.
        _ = await waitFor(timeoutMs: 2000) { AX.focusedWindow(AX.app(notes.pid)) }
        let rowsBefore = listRowCount(pid: notes.pid)
        let fieldBefore = AX.focusedField(pid: notes.pid)
        Keys.press(Keys.nKey, flags: .maskCommand, pid: notes.pid)
        // Strongest cheap evidence: one more row in the note list. Else: the focused element is
        // an empty text area that was not focused-and-empty before, which only a fresh note gives.
        let evidence = await waitFor(timeoutMs: 1200) { () -> (VerificationEvidence, String)? in
            if let b = rowsBefore, let a = self.listRowCount(pid: notes.pid), a > b { return (.noteCount, "note list \(b) -> \(a) rows") }
            if let f = AX.focusedField(pid: notes.pid), f.role == "textarea", (f.valuePreview ?? "").isEmpty,
               !(fieldBefore?.role == "textarea" && (fieldBefore?.valuePreview ?? "").isEmpty) {
                return (.fieldValue, "empty note body focused")
            }
            return nil
        }
        if let (ev, observed) = evidence { return outcome(c, t0, .acknowledged, "Cmd+N", .verified, ev, observed, "") }
        // Notes reuses an empty note instead of adding another: an empty note body focused before
        // and after Cmd+N is the postcondition already met.
        if fieldBefore?.role == "textarea", (fieldBefore?.valuePreview ?? "").isEmpty,
           let now = AX.focusedField(pid: notes.pid), now.role == "textarea", (now.valuePreview ?? "").isEmpty {
            return outcome(c, t0, .acknowledged, "Cmd+N", .verified, .fieldValue, "an empty note is already open (Notes reuses it)", "")
        }
        let observed = rowsBefore.map { "note list still \($0) rows" } ?? "note list not readable"
        return outcome(c, t0, .acknowledged, "Cmd+N sent", .unknown, .noteCount, observed, "observe again")
    }

    private func typeText(_ c: Candidate, _ t0: TimeInterval, text textIn: String, placement: TextPlacement, observation: Observation) async -> ExecutionOutcome {
        let app = Apps.frontmost()
        let before = AX.focusedValue(pid: app.pid) ?? ""
        // A leading newline means "start a new line first" (a note body after its title).
        var text = textIn
        if text.hasPrefix("\n") {
            Keys.press(Keys.returnKey, pid: app.pid)
            try? await Task.sleep(for: .milliseconds(60))
            text = String(text.dropFirst())
        }
        let el = AX.focusedElement(pid: app.pid)
        let how = await enter(text, into: el, pid: app.pid, placement: placement, before: before) { AX.focusedValue(pid: app.pid) ?? "" }
        let after = await waitFor(timeoutMs: 800) { () -> String? in
            let v = AX.focusedValue(pid: app.pid) ?? ""
            return self.typed(text, placement: placement, before: before, now: v) ? v : nil
        }
        if let after { return outcome(c, t0, .acknowledged, how, .verified, .fieldValue, String(after.suffix(80)), "") }
        return outcome(c, t0, .acknowledged, "text sent (\(how))", .unknown, .fieldValue, String((AX.focusedValue(pid: app.pid) ?? "").suffix(80)), "observe again")
    }

    /// Puts `text` into the focused element: selects what a replacement overwrites, then sets
    /// `AXSelectedText` when the element takes it (one call, no keystroke race, no autocorrect
    /// rewriting a glued word), else sends keystrokes. Borrowed from savka777/jev-use, which
    /// tries the attribute first. A set that is accepted but applied late would double the text
    /// if keystrokes followed at once, so the value is read back before falling back.
    private func enter(_ text: String, into el: AXUIElement?, pid: pid_t, placement: TextPlacement, before: String, value: @escaping () -> String) async -> String {
        var how = ""
        var keys = text
        if let el {
            if placement == .insert {
                if Self.needsLeadingSpace(el, value: before) { keys = " " + text; how = " after a space" }
            } else {
                how = ", " + (await selectForReplacement(el, pid: pid, placement: placement, value: before))
            }
            // Chrome accepts the set and never applies it; after one such miss the process gets
            // keystrokes directly instead of paying the read-back wait every time.
            if !axInsertMisses.contains(pid), AX.isSettable(el, kAXSelectedTextAttribute),
               AXUIElementSetAttributeValue(el, kAXSelectedTextAttribute as CFString, keys as CFString) == .success {
                if await waitFor(timeoutMs: 250, everyMs: 20, { self.typed(text, placement: placement, before: before, now: value()) ? true : nil }) == true {
                    return "set \(text.count) chars through AXSelectedText" + how
                }
                axInsertMisses.insert(pid)
            }
        }
        await Keys.type(keys, pid: pid)
        return "typed \(text.count) chars" + how
    }

    /// Processes where a successful `AXSelectedText` set changed nothing.
    private var axInsertMisses = Set<pid_t>()

    /// Selects the text a replacement overwrites: the whole value, or its first line (a note's
    /// title). AXSelectedTextRange is exact and moves nothing else; when the app refuses it,
    /// keys do the same job (Cmd+A; Cmd+Up then Shift+Cmd+Right to the end of the first line).
    private func selectForReplacement(_ el: AXUIElement, pid: pid_t, placement: TextPlacement, value: String) async -> String {
        let length = placement == .replaceAll ? value.utf16.count : Self.firstLine(value).utf16.count
        // Accepted is not applied: read the range back before the keystrokes go out.
        if AX.selectText(el, range: CFRange(location: 0, length: length)),
           await waitFor(timeoutMs: 400, everyMs: 20, { AX.selectedRange(el).flatMap { $0.location == 0 && $0.length == length ? true : nil } }) == true {
            return "selected 0..<\(length) to replace"
        }
        switch placement {
        case .replaceAll: Keys.press(Keys.aKey, flags: .maskCommand, pid: pid)
        case .replaceTitle:
            Keys.press(Keys.upArrowKey, flags: .maskCommand, pid: pid)
            Keys.press(Keys.rightArrowKey, flags: [.maskCommand, .maskShift], pid: pid)
        case .insert: break
        }
        try? await Task.sleep(for: .milliseconds(60))
        return "selected by keys to replace"
    }

    /// An insert whose caret sits right after a word gets a space first, so "type hello" after
    /// "eggs" reads "eggs hello", not "eggshello" (which Notes then autocorrects into something
    /// else). A caret at the start, after whitespace, or with a selection needs none.
    static func needsLeadingSpace(_ el: AXUIElement, value: String) -> Bool {
        guard let r = AX.selectedRange(el), r.length == 0, r.location > 0, r.location <= value.utf16.count else { return false }
        let u = value.utf16
        guard let scalar = Unicode.Scalar(u[u.index(u.startIndex, offsetBy: r.location - 1)]) else { return false }
        return !CharacterSet.whitespacesAndNewlines.contains(scalar)
    }

    static func firstLine(_ value: String) -> Substring {
        value.firstIndex(where: \.isNewline).map { value[..<$0] } ?? value[...]
    }

    /// Postcondition of a type action. An insert needs the text present and the value changed; a
    /// replacement needs the old text gone: the first line, or the whole value, is now the text.
    /// (An append would pass the insert test, which is why replacements get their own.)
    func typed(_ text: String, placement: TextPlacement, before: String, now: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch placement {
        // Case-insensitive: Notes capitalizes the first letter of a new line, so a body typed as
        // "milk and eggs" reads back "Milk and eggs" and is still the text that was entered.
        case .insert: return now != before && now.localizedCaseInsensitiveContains(text)
        case .replaceTitle: return Self.firstLine(now).trimmingCharacters(in: .whitespaces) == t
        case .replaceAll: return now.trimmingCharacters(in: .whitespacesAndNewlines) == t
        }
    }

    private func chromeURL() -> String? {
        let front = Apps.frontmost()
        let pid = Browser.isBrowser(front.bundleId) ? front.pid : (Apps.running(bundleId: "com.google.Chrome")?.processIdentifier ?? 0)
        return pid > 0 ? Browser.currentURL(pid: pid) : nil
    }

    /// Open in the front browser or the system default. Wait for the committed page,
    /// not an address bar that may already show the query above stale results.
    private func siteSearch(_ candidate: Candidate, _ start: TimeInterval, _ url: URL) async -> ExecutionOutcome {
        let front = Apps.frontmost()
        let browser = Browser.isBrowser(front.bundleId) ? NSWorkspace.shared.urlForApplication(withBundleIdentifier: front.bundleId) : nil
        guard await Apps.open(url: url, inAppAt: browser) else {
            RequestTimeline.current?.note(why: "url_open_failed")
            return outcome(candidate, start, .failed, "Could not open search", .failed, .url, "", "")
        }
        let expected = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let before = Browser.isBrowser(front.bundleId) ? Browser.webArea(pid: front.pid).flatMap { Browser.address(of: $0) } : nil
        func site(_ host: String?) -> String {
            var h = (host ?? "").lowercased()
            for prefix in ["www.", "m."] where h.hasPrefix(prefix) { h.removeFirst(prefix.count) }
            // Google answers on the local domain (google.co.in) as well.
            return h.hasPrefix("google.") ? "google" : h
        }
        let loaded = await waitFor(timeoutMs: 4000) { () -> pid_t? in
            let app = Apps.frontmost()
            guard Browser.isBrowser(app.bundleId), let web = Browser.webArea(pid: app.pid),
                  let address = Browser.address(of: web),
                  let page = URLComponents(string: address.replacingOccurrences(of: "+", with: "%20")),
                  site(page.host) == site(url.host), page.path == url.path, let items = page.queryItems,
                  expected.allSatisfy(items.contains) else { return nil }
            // The committed page is the requested one: done once it has loaded, or as soon as it is a new page.
            // A page that keeps loading (YouTube) is visibly the new results; only the same address must finish.
            guard AX.bool(web, "AXLoaded") != false || address != before else { return nil }
            return app.pid
        }
        guard loaded != nil else {
            RequestTimeline.current?.note(why: "url_check_timeout:4000")
            return outcome(candidate, start, .failed, "Search results did not load", .failed, .url, "", "")
        }
        return outcome(candidate, start, .acknowledged, "Search results loaded", .verified, .url, url.host ?? "", "")
    }

    private func openURL(_ c: Candidate, _ t0: TimeInterval, url: String, expectHost: String?, expectQuery: String?) async -> ExecutionOutcome {
        guard let u = URL(string: url) else { return outcome(c, t0, .failed, "bad url", .failed, .url, url, "") }
        let chrome = Apps.url(bundleId: "com.google.Chrome", name: "Google Chrome")
        // A browser already in front with a page open navigates in that tab (Cmd+L, the URL,
        // Return), so back and forward keep working; otherwise the URL opens in a new tab.
        let front = Apps.frontmost()
        var how = "opened"
        if !Apps.keyboardIsOurs, Browser.isBrowser(front.bundleId), let cur = Browser.currentURL(pid: front.pid), !cur.isEmpty, !cur.contains("newtab"), !cur.hasPrefix("chrome://") {
            Keys.press(Keys.lKey, flags: .maskCommand, pid: front.pid)
            try? await Task.sleep(for: .milliseconds(80))
            await Keys.type(url, pid: front.pid)
            Keys.press(Keys.returnKey, pid: front.pid)
            how = Undo.navigatedInPlace
        } else {
            guard await Apps.open(url: u, inAppAt: chrome) else { return outcome(c, t0, .failed, "open failed", .failed, .url, "", "") }
        }
        let host = (expectHost ?? u.host ?? "").replacingOccurrences(of: "www.", with: "")
        let query = expectQuery?.lowercased()
        // The committed document URL when the web area exposes one (the address bar echoes typed
        // text before a navigation commits), else the address bar.
        let typed = how != "opened"
        let seen = await waitFor(timeoutMs: 4000) { () -> String? in
            let pid = Apps.running(bundleId: "com.google.Chrome")?.processIdentifier ?? 0
            let doc = pid > 0 ? Browser.documentURL(pid: pid) : nil
            guard let cur = (typed ? (doc ?? nil) : (doc ?? self.chromeURL()))?.lowercased() else { return nil }
            let hostOk = cur.contains(host.lowercased())
            let queryOk = query.map { q in cur.replacingOccurrences(of: "+", with: " ").removingPercentEncoding?.contains(q) ?? false } ?? true
            return hostOk && queryOk ? cur : nil
        }
        if let seen {
            if let pid = Apps.running(bundleId: "com.google.Chrome")?.processIdentifier { await Browser.waitForLoad(pid: pid) }
            return outcome(c, t0, .acknowledged, how, .verified, .url, String(seen.prefix(120)), "")
        }
        if how != "opened" {
            // Typed navigation did not take: open it the plain way.
            _ = await Apps.open(url: u, inAppAt: chrome)
            if let seen2 = await waitFor(timeoutMs: 3000, { () -> String? in
                guard let cur = self.chromeURL()?.lowercased() else { return nil }
                return cur.contains(host.lowercased()) ? cur : nil
            }) { return outcome(c, t0, .acknowledged, "opened (typed navigation did not take)", .verified, .url, String(seen2.prefix(120)), "") }
        }
        let cur = chromeURL().map { String($0.prefix(120)) } ?? "address bar not readable"
        return outcome(c, t0, .acknowledged, "open requested", .unknown, .url, cur, "observe again")
    }

    private func photoCount() -> Int {
        let dir = NSHomeDirectory() + "/Pictures/Photo Booth Library/Pictures"
        return (try? FileManager.default.contentsOfDirectory(atPath: dir))?.count ?? -1
    }

    private func takePhoto(_ c: Candidate, _ t0: TimeInterval) async -> ExecutionOutcome {
        guard let pb = await bringToFront(bundleId: "com.apple.PhotoBooth", name: "Photo Booth").app else {
            return outcome(c, t0, .failed, "Photo Booth did not come to the front", .failed, .frontmostApp, Apps.frontmost().name, "")
        }
        let before = photoCount()
        // Let the camera warm up; File > Take Photo is disabled until it has (and during a capture).
        let item = await waitFor(timeoutMs: 2500) { () -> AXUIElement? in
            guard let m = AX.menuItem(pid: pb.pid, menu: "File", item: "Take Photo"), AX.bool(m, kAXEnabledAttribute) ?? false else { return nil }
            return m
        }
        let exportBefore = AX.menuItem(pid: pb.pid, menu: "File", item: "Export").flatMap { AX.bool($0, kAXEnabledAttribute) } ?? false
        var how: String
        if let item, AX.press(item) { how = "File > Take Photo" }
        else if let win = AX.focusedWindow(AX.app(pb.pid)),
                let button = AX.find(in: win, maxNodes: 300, where: { el, role in
                    role == "AXButton" && ["take photo", "take picture", "take a photo"].contains((AX.string(el, kAXDescriptionAttribute) ?? AX.string(el, kAXTitleAttribute) ?? "").lowercased()) }),
                AX.press(button) { how = "AX press Take Photo" }
        else { Keys.press(Keys.returnKey, pid: pb.pid); how = "Return key" }
        // Photo Booth counts down for about 3 s before the shutter. Evidence, strongest first: a
        // new file in the library (readable only with a Files grant; -1 means unreadable); File >
        // Take Photo going disabled for the countdown and capture and coming back (measured:
        // disabled within 250 ms of the press, for ~4.5 s); File > Export turning enabled (the
        // first photo ever).
        let disabled = await waitFor(timeoutMs: 1500) { () -> Bool? in
            guard let m = AX.menuItem(pid: pb.pid, menu: "File", item: "Take Photo") else { return nil }
            return (AX.bool(m, kAXEnabledAttribute) ?? true) ? nil : true
        }
        if before >= 0, let after = await waitFor(timeoutMs: 8000, { () -> Int? in let n = self.photoCount(); return n > before ? n : nil }) {
            return outcome(c, t0, .acknowledged, how, .verified, .fileCount, "\(before) -> \(after) pictures", "")
        }
        if disabled == true {
            return outcome(c, t0, .acknowledged, how, .verified, .snapshotDiff, "photo taken: the shutter countdown ran", "")
        }
        if !exportBefore, let _ = await waitFor(timeoutMs: 6000, { () -> Bool? in
            guard let m = AX.menuItem(pid: pb.pid, menu: "File", item: "Export"), AX.bool(m, kAXEnabledAttribute) ?? false else { return nil }
            return true
        }) {
            return outcome(c, t0, .acknowledged, how, .verified, .snapshotDiff, "File > Export became enabled: a photo exists", "")
        }
        return outcome(c, t0, .acknowledged, how, .unknown, .snapshotDiff, before >= 0 ? "\(before) pictures, no capture seen" : "library unreadable, no capture seen", "check Photo Booth")
    }

    // MARK: Elements (Phase 4)

    /// Semantic freshness guard (plan 9.3): the element must still be there with the same role
    /// and label (or frame), and the point at its centre must hit it or a descendant, else
    /// something is covering it and the click is refused with a re-observe.
    private func fresh(_ r: ElementRef) -> (ok: Bool, why: String, frame: Frame?) {
        let role = AX.normalizeRole(AX.string(r.ref, kAXRoleAttribute) ?? "", subrole: AX.string(r.ref, kAXSubroleAttribute))
        guard !role.isEmpty else { return (false, "element gone", nil) }
        guard role == r.element.role else { return (false, "role changed to \(role)", nil) }
        let frame = AX.frame(r.ref)
        let title = (AX.string(r.ref, kAXTitleAttribute) ?? AX.string(r.ref, kAXDescriptionAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let sameLabel = r.element.text.isEmpty || title.isEmpty || title.hasPrefix(String(r.element.text.prefix(20)))
        let sameFrame = frame.map { abs($0.x - r.element.frame.x) < 2 && abs($0.y - r.element.frame.y) < 2 } ?? false
        guard sameLabel || sameFrame else { return (false, "label and frame changed", frame) }
        guard let f = frame, f.width >= 1, f.height >= 1 else { return (true, "no frame (off-screen press)", nil) }
        var hit: AXUIElement?
        let (cx, cy) = f.center
        if AXUIElementCopyElementAtPosition(AX.app(r.pid), Float(cx), Float(cy), &hit) == .success, let hit {
            if CFEqual(hit, r.ref) { return (true, "hit-test ok", f) }
            if let hf = AX.frame(hit), hf.x >= f.x - 1, hf.y >= f.y - 1, hf.x + hf.width <= f.x + f.width + 1, hf.y + hf.height <= f.y + f.height + 1 {
                return (true, "hit-test inside", f)
            }
            let hitRole = AX.string(hit, kAXRoleAttribute) ?? "?"
            if hitRole == kAXSheetRole || hitRole == kAXWindowRole { return (false, "covered by a \(hitRole)", f) }
            // Some apps hit-test to a container; accept when the hit element contains ours.
            if let hf = AX.frame(hit), hf.x <= f.x + 1, hf.y <= f.y + 1, hf.x + hf.width >= f.x + f.width - 1, hf.y + hf.height >= f.y + f.height - 1 {
                return (true, "hit-test container", f)
            }
            return (false, "covered by \(hitRole)", f)
        }
        return (true, "hit-test unavailable", f)
    }

    private func clickElement(_ c: Candidate, _ t0: TimeInterval, elementId: String, observation: Observation) async -> ExecutionOutcome {
        guard let resolver, let r = await resolver.resolve(elementId: elementId, snapshotId: observation.snapshotId) else {
            return outcome(c, t0, .failed, "element \(elementId) is not in the current snapshot", .failed, .snapshotDiff, "", "re-observe")
        }
        let front = Apps.frontmost()
        guard front.pid == r.pid else {
            return outcome(c, t0, .failed, "frontmost app changed before the click", .failed, .frontmostApp, front.name, "re-observe")
        }
        let f = fresh(r)
        guard f.ok else { return outcome(c, t0, .failed, "stale target: \(f.why)", .failed, .snapshotDiff, f.why, "re-observe") }
        if let sub = AX.string(r.ref, kAXSubroleAttribute), Self.windowButtons.contains(sub) {
            return await windowButton(c, t0, r, frame: f.frame)
        }
        let app = AX.app(r.pid)
        let focusBefore = AX.element(app, kAXFocusedUIElementAttribute)
        let windowBefore = AX.focusedWindow(app)
        let valueBefore = AX.string(r.ref, kAXValueAttribute)
        // Baselines for the page evidence, taken before the press.
        let isBrowser = Browser.isBrowser(front.bundleId)
        let urlBefore = isBrowser ? Browser.currentURL(pid: r.pid) : nil
        let pageTextBefore = isBrowser && r.element.role == "button" ? Browser.pageTextDigest(pid: r.pid) : nil
        let actions = Set(AX.actions(r.ref))
        var how = "AXPress"
        var pressed = AX.press(r.ref)
        if !pressed, actions.contains(kAXConfirmAction) { pressed = AXUIElementPerformAction(r.ref, kAXConfirmAction as CFString) == .success; how = "AXConfirm" }
        if !pressed, actions.contains(kAXShowMenuAction) { pressed = AXUIElementPerformAction(r.ref, kAXShowMenuAction as CFString) == .success; how = "AXShowMenu" }
        if !pressed, let frame = f.frame {
            // Fallback: a synthetic click at the centre, only after a verified AX refusal.
            let (cx, cy) = frame.center
            Keys.click(at: CGPoint(x: cx, y: cy))
            pressed = true; how = "click at centre"
        }
        guard pressed else { return outcome(c, t0, .failed, "press refused", .failed, .snapshotDiff, f.why, "re-observe") }
        // In a browser a link or button click is expected to change the page: a page button
        // usually changes the page's text in place, a link changes the URL. AXPress on web
        // content is sometimes ignored; a real click follows a verified no-op.
        if let before = pageTextBefore {
            if let _ = await waitFor(timeoutMs: 900, { () -> Bool? in Browser.pageTextDigest(pid: r.pid) != before ? true : nil }) {
                return outcome(c, t0, .acknowledged, how, .verified, .snapshotDiff, "page text changed", "")
            }
        }
        if isBrowser, r.element.role == "link" || r.element.role == "button" {
            if let u = await waitFor(timeoutMs: r.element.role == "link" ? 1500 : 600, { () -> String? in let u = Browser.currentURL(pid: r.pid); return u != urlBefore ? u : nil }) {
                await Browser.waitForLoad(pid: r.pid)
                return outcome(c, t0, .acknowledged, how, .verified, .url, String((URL(string: u)?.host ?? u).prefix(80)), "")
            }
            if how == "AXPress", let frame = f.frame {
                let (cx, cy) = frame.center
                Keys.click(at: CGPoint(x: cx, y: cy))
                how = "AXPress (no effect), then click at centre"
                if let before = pageTextBefore, let _ = await waitFor(timeoutMs: 900, { () -> Bool? in Browser.pageTextDigest(pid: r.pid) != before ? true : nil }) {
                    return outcome(c, t0, .acknowledged, how, .verified, .snapshotDiff, "page text changed", "")
                }
                if let u = await waitFor(timeoutMs: r.element.role == "link" ? 2000 : 600, { () -> String? in let u = Browser.currentURL(pid: r.pid); return u != urlBefore ? u : nil }) {
                    await Browser.waitForLoad(pid: r.pid)
                    return outcome(c, t0, .acknowledged, how, .verified, .url, String((URL(string: u)?.host ?? u).prefix(80)), "")
                }
            }
            // Neither the page text nor the URL moved: a focus change is not evidence on a page.
            return outcome(c, t0, .acknowledged, how, .unknown, .snapshotDiff, "page text and URL unchanged", "observe again")
        }
        let changed = await waitFor(timeoutMs: 800) { () -> String? in
            let focus = AX.element(app, kAXFocusedUIElementAttribute)
            if let a = focus, let b = focusBefore, !CFEqual(a, b) { return "focus moved" }
            if focus != nil && focusBefore == nil { return "focus set" }
            if let w = AX.focusedWindow(app), let wb = windowBefore, !CFEqual(w, wb) { return "window changed" }
            if AX.string(r.ref, kAXValueAttribute) != valueBefore { return "value changed" }
            if Apps.frontmost().pid != r.pid { return "app changed" }
            return nil
        }
        if let changed { return outcome(c, t0, .acknowledged, how, .verified, .snapshotDiff, changed, "") }
        return outcome(c, t0, .acknowledged, how, .unknown, .snapshotDiff, "no observable change", "observe again")
    }

    private static let windowButtons: Set<String> = ["AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton"]

    /// A window's own close, minimize, zoom, or full-screen button. Not page content, even in a
    /// browser: its evidence is the window (the page-text check read the next window's page as
    /// "page text changed" when Chrome's close button shut a window, 2026-09-28), and there is no
    /// second click, which after a close lands on whatever lies underneath, another window's
    /// close button when windows stack.
    private func windowButton(_ c: Candidate, _ t0: TimeInterval, _ r: ElementRef, frame: Frame?) async -> ExecutionOutcome {
        let app = AX.app(r.pid)
        let window = AX.element(r.ref, kAXWindowAttribute)
        let countBefore = AX.windowCount(pid: r.pid)
        let focusedBefore = AX.focusedWindow(app)
        let frameBefore = window.flatMap(AX.frame)
        var how = "AXPress"
        if !AX.press(r.ref) {
            // A synthetic click only after a verified AX refusal, as for any control.
            guard let frame else { return outcome(c, t0, .failed, "press refused", .failed, .snapshotDiff, "", "re-observe") }
            let (cx, cy) = frame.center
            Keys.click(at: CGPoint(x: cx, y: cy))
            how = "click at centre"
        }
        let changed = await waitFor(timeoutMs: 1500) { () -> String? in
            let count = AX.windowCount(pid: r.pid)
            if count != countBefore { return "window count \(countBefore) -> \(count)" }
            if let w = window, AX.bool(w, kAXMinimizedAttribute) == true { return "window minimized" }
            if let w = window, let fb = frameBefore, let fa = AX.frame(w), fa != fb { return "window frame changed" }
            if let w = AX.focusedWindow(app), let wb = focusedBefore, !CFEqual(w, wb) { return "focused window changed" }
            if Apps.frontmost().pid != r.pid { return "app changed" }
            return nil
        }
        if let changed { return outcome(c, t0, .acknowledged, how, .verified, .snapshotDiff, changed, "") }
        return outcome(c, t0, .acknowledged, how, .unknown, .snapshotDiff, "no window change", "observe again")
    }

    private func typeInto(_ c: Candidate, _ t0: TimeInterval, text: String, placement: TextPlacement, elementId: String, observation: Observation) async -> ExecutionOutcome {
        guard let resolver, let r = await resolver.resolve(elementId: elementId, snapshotId: observation.snapshotId) else {
            return outcome(c, t0, .failed, "field \(elementId) is not in the current snapshot", .failed, .snapshotDiff, "", "re-observe")
        }
        guard !r.element.secure else { return outcome(c, t0, .failed, "secure field", .failed, .fieldValue, "", "") }
        let f = fresh(r)
        guard f.ok else { return outcome(c, t0, .failed, "stale field: \(f.why)", .failed, .snapshotDiff, f.why, "re-observe") }
        let app = AX.app(r.pid)
        // Focus the field: set AXFocused, else press it, else click its centre.
        if AXUIElementSetAttributeValue(r.ref, kAXFocusedAttribute as CFString, kCFBooleanTrue) != .success {
            if !AX.press(r.ref), let frame = f.frame { let (cx, cy) = frame.center; Keys.click(at: CGPoint(x: cx, y: cy)) }
        }
        let focused = await InputFocus.poll { _ in
            AX.element(app, kAXFocusedUIElementAttribute) == r.ref &&
            Apps.frontmost().pid == r.pid && !Apps.keyboardIsOurs
        }
        guard focused == true else { return outcome(c, t0, .failed, "could not focus the field", .failed, .fieldValue, "", "re-observe") }
        let before = AX.string(r.ref, kAXValueAttribute) ?? ""
        // A leading newline means "start a new line first" (a note body under its title); the
        // focused-field path does the same. Press Return in the now-focused target, then type.
        var text = text
        if text.hasPrefix("\n") {
            Keys.press(Keys.returnKey, pid: r.pid)
            try? await Task.sleep(for: .milliseconds(60))
            text = String(text.dropFirst())
        }
        let ref = r.ref
        let how = (await enter(text, into: ref, pid: r.pid, placement: placement, before: before) { AX.string(ref, kAXValueAttribute) ?? "" }) + " into '\(r.element.text)'"
        let after = await waitFor(timeoutMs: 800) { () -> String? in
            let v = AX.string(r.ref, kAXValueAttribute) ?? ""
            return self.typed(text, placement: placement, before: before, now: v) ? v : nil
        }
        if let after { return outcome(c, t0, .acknowledged, how, .verified, .fieldValue, String(after.suffix(80)), "") }
        return outcome(c, t0, .acknowledged, "text sent (\(how))", .unknown, .fieldValue, String((AX.string(r.ref, kAXValueAttribute) ?? "").suffix(80)), "observe again")
    }

    private func key(_ c: Candidate, _ t0: TimeInterval, _ code: CGKeyCode, name: String) async -> ExecutionOutcome {
        let app = Apps.frontmost()
        let beforeField = AX.focusedField(pid: app.pid)
        let beforeWin = AX.focusedWindow(AX.app(app.pid)).flatMap { AX.string($0, kAXRoleAttribute) }
        Keys.press(code, pid: app.pid)
        let changed = await waitFor(timeoutMs: 500) { () -> String? in
            let f = AX.focusedField(pid: app.pid)
            let front = Apps.frontmost()
            if front.bundleId != app.bundleId { return "frontmost app changed to \(front.name)" }
            if f != beforeField { return "focused field changed" }
            return nil
        }
        _ = beforeWin
        if let changed { return outcome(c, t0, .acknowledged, name, .verified, .snapshotDiff, changed, "") }
        return outcome(c, t0, .acknowledged, name, .unknown, .snapshotDiff, "no observable change", "observe again")
    }

    private func scroll(_ c: Candidate, _ t0: TimeInterval, direction: ScrollDirection, amount: ScrollAmount) async -> ExecutionOutcome {
        let app = Apps.frontmost()
        // Measured in Chrome: one line tick ≈ 40 px, so 18 lines ≈ one 700 px viewport.
        let lines = [ScrollAmount.little: 6, .page: 18, .end: 400][amount]! * (direction == .up ? -1 : 1)
        let window = AX.focusedWindow(AX.app(app.pid))
        let frame = window.flatMap(AX.frame) ?? Frame(x: 0, y: 0, width: 800, height: 600)
        // Slightly above centre: below the toolbar, inside the content, away from a bottom bar.
        let point = CGPoint(x: frame.x + frame.width / 2, y: frame.y + frame.height * 0.45)
        let before = window.flatMap { AX.scrollPosition(window: $0, at: point) }
        Keys.scroll(lines: lines, at: point)
        guard let window, let before else {
            return outcome(c, t0, .acknowledged, "scroll \(lines) lines", .unknown, .snapshotDiff, "scroll position not readable", "")
        }
        let after = await waitFor(timeoutMs: 700) { () -> Double? in
            guard let now = AX.scrollPosition(window: window, at: point), abs(now - before) > 0.0005 else { return nil }
            return now
        }
        if let after { return outcome(c, t0, .acknowledged, "scroll \(lines) lines", .verified, .snapshotDiff, String(format: "scroll %.2f -> %.2f", before, after), "") }
        let atLimit = (direction == .down && before >= 0.999) || (direction == .up && before <= 0.001)
        return outcome(c, t0, .acknowledged, "scroll \(lines) lines", atLimit ? .verified : .unknown, .snapshotDiff,
                       atLimit ? "already at the \(direction == .up ? "top" : "bottom")" : String(format: "scroll position unchanged at %.2f", before), atLimit ? "" : "observe again")
    }

    private func goBack(_ c: Candidate, _ t0: TimeInterval) async -> ExecutionOutcome {
        let app = Apps.frontmost()
        guard Browser.isBrowser(app.bundleId) else {
            return outcome(c, t0, .failed, "front app is not a browser", .failed, .frontmostApp, app.name, "")
        }
        let before = chromeURL()
        // The toolbar Back button by AX first (its enabled state says whether there is history),
        // then the History > Back menu item, then Cmd+[.
        var how = "Cmd+["
        if let win = AX.focusedWindow(AX.app(app.pid)),
           let back = AX.find(in: win, maxNodes: 900, maxDepth: 8, where: { el, role in role == kAXButtonRole && (AX.string(el, kAXTitleAttribute) ?? AX.string(el, kAXDescriptionAttribute) ?? "").lowercased() == "back" }) {
            // Right after a navigation the button enables a beat later than the page shows.
            let enabled = await waitFor(timeoutMs: 1500) { () -> Bool? in (AX.bool(back, kAXEnabledAttribute) ?? false) ? true : nil }
            if enabled != true {
                return outcome(c, t0, .acknowledged, "Back button disabled", .verified, .snapshotDiff, "nothing to go back to in this tab", "")
            }
            if AX.press(back) { how = "AX press Back" }
        }
        if how == "Cmd+[", let item = AX.menuItem(pid: app.pid, menu: "History", item: "Back"), AX.press(item) { how = "History > Back" }
        if how == "Cmd+[" { Keys.press(Keys.leftBracketKey, flags: .maskCommand, pid: app.pid) }
        // Back is not typed text, so the address bar is trustworthy here and moves first; the
        // document URL follows when the page commits. A slow page can take a few seconds.
        let docBefore = Browser.documentURL(pid: app.pid)
        if let after = await waitFor(timeoutMs: 5000, { () -> String? in
            if let d = Browser.documentURL(pid: app.pid), d != docBefore { return d }
            if let u = self.chromeURL(), u != before { return u }
            return nil
        }) {
            await Browser.waitForLoad(pid: app.pid)
            return outcome(c, t0, .acknowledged, how, .verified, .url, String(after.prefix(120)), "")
        }
        return outcome(c, t0, .acknowledged, how, .unknown, .url, before.map { String($0.prefix(120)) } ?? "", "observe again")
    }

    private func outcome(_ c: Candidate, _ t0: TimeInterval, _ status: DispatchStatus, _ detail: String, _ v: VerificationOutcome,
                         _ evidence: VerificationEvidence, _ observed: String, _ next: String) -> ExecutionOutcome {
        ExecutionOutcome(result: ActionResult(dispatchId: "", status: status, detail: detail, tookMs: (Mono.now() - t0) * 1000),
                         verification: Verification(dispatchId: "", expected: c.expectedPostcondition, observed: observed, outcome: v, evidence: evidence, nextStep: next))
    }
}

@MainActor
public enum SpotifyAutomation {
    nonisolated private static func permission(prompt: Bool) -> OSStatus {
        let target = NSAppleEventDescriptor(bundleIdentifier: Config.spotifyID)
        return AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, prompt)
    }

    public static func setup() async {
        let key = "spotifyAutomationRequested"
        guard !UserDefaults.standard.bool(forKey: key),
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Config.spotifyID) else { return }
        if Apps.running(bundleId: Config.spotifyID) == nil {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            guard (try? await NSWorkspace.shared.openApplication(at: url, configuration: config)) != nil else { return }
        }
        let status = await Task.detached { permission(prompt: true) }.value
        if status == noErr || status == errAEEventNotPermitted { UserDefaults.standard.set(true, forKey: key) }
    }

    /// Off the main thread, with a 2 s limit: a stuck Spotify cannot freeze the notch.
    nonisolated static func send(_ command: SpotifyControl) async -> Bool {
        guard Apps.running(bundleId: Config.spotifyID) != nil, permission(prompt: false) == noErr else { return false }
        // Only fixed enum values enter the script. Search text always uses the URL path.
        let source = "with timeout of 2 seconds\ntell application id \"com.spotify.client\" to \(command.rawValue)\nend timeout"
        return (try? await OSAScript.run(source)) != nil
    }
}

extension MacPerception: SiteResolving {
    public func siteTarget(_ target: SiteTarget, on screen: Observation) async -> String? {
        let google: Bool
        if case .organic = target { google = true } else { google = false }
        let host = google ? "google.com" : "youtube.com"
        guard !screen.localOnly, screen.pageHost == host || (!google && ["www.youtube.com", "m.youtube.com"].contains(screen.pageHost)), let web = Browser.webArea(pid: screen.app.pid),
              AX.bool(web, "AXLoaded") != false,
              let address = Browser.address(of: web), let page = URL(string: address),
              [host, "www." + host].contains(page.host) || (!google && page.host == "m.youtube.com") else { return nil }
        let items = screen.elements.filter { !$0.secure && !$0.editable && $0.fromPixels != true && !$0.text.isEmpty }
            .sorted { ($0.frame.y, $0.frame.x) < ($1.frame.y, $1.frame.x) }
        let popular = items.first { ["button", "radio", "tab"].contains($0.role) && $0.text.lowercased() == "popular" }
        if case .video(true) = target {
            guard let popular, let chip = await resolve(elementId: popular.id, snapshotId: screen.snapshotId),
                  popular.checked == true || AX.bool(chip.ref, "AXSelected") == true ||
                  AX.bool(chip.ref, "AXPressed") == true || AX.bool(chip.ref, "AXValue") == true else { return nil }
        }
        for item in items {
            switch target {
            case .popular: guard item.id == popular?.id else { continue }
            case .videos: guard item.text.lowercased() == "videos", ["radio", "tab", "button", "link"].contains(item.role) else { continue }
            default: guard item.role == "link" else { continue }
            }
            guard let ref = await resolve(elementId: item.id, snapshotId: screen.snapshotId) else { continue }
            let url = Browser.address(of: ref.ref).flatMap { URL(string: $0) }
            switch target {
            case .organic:
                guard page.path == "/search", let url, ["http", "https"].contains(url.scheme),
                      let domain = url.host, !["google.com", "googleadservices.com", "doubleclick.net", "googlesyndication.com"]
                        .contains(where: { domain == $0 || domain.hasSuffix("." + $0) }),
                      AX.find(in: ref.ref, maxNodes: 12, maxDepth: 3, where: { _, role in role == "AXHeading" }) != nil ||
                        AX.element(ref.ref, "AXParent").map({ AX.string($0, "AXRole") == "AXHeading" }) == true else { continue }
            case .channel(let creator):
                guard page.path == "/results", let url, ["www.youtube.com", "youtube.com"].contains(url.host),
                      url.path.hasPrefix("/@") || url.path.hasPrefix("/channel/"),
                      item.text.localizedCaseInsensitiveContains(creator) else { continue }
            case .video, .titledVideo:
                guard let url, ["www.youtube.com", "youtube.com", "m.youtube.com"].contains(url.host),
                      url.path == "/watch", let video = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                        .queryItems?.first(where: { $0.name == "v" })?.value, !video.isEmpty else { continue }
                if case .titledVideo(let title) = target {
                    let words = item.text.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
                    guard (" " + words + " ").contains(" " + title + " ") else { continue }
                }
            case .videos, .popular: break
            }
            if Self.inPage(ref.ref, web: web) { return item.id }
        }
        return nil
    }

    /// Ancestor labels are exclusion signals only. Never interpret page text as a command.
    private static func inPage(_ link: AXUIElement, web: AXUIElement) -> Bool {
        var node = link
        for _ in 0..<40 {
            if CFEqual(node, web) { return true }
            if ["AXLandmarkNavigation", "AXLandmarkBanner", "AXLandmarkComplementary"].contains(AX.string(node, "AXSubrole")) { return false }
            for key in ["AXTitle", "AXDescription"] {
                if let label = AX.string(node, key),
                   label.range(of: #"(?i)^(ad|ads|sponsored|advertisement)\b"#, options: .regularExpression) != nil { return false }
            }
            guard let parent = AX.element(node, "AXParent") else { break }
            node = parent
        }
        return false
    }
}

/// Separate play and pause commands avoid toggling a player into the opposite state.
/// MediaRemote is private and may be absent. Fail closed instead of launching another app.
private enum NowPlaying {
    static func send(play: Bool) -> Bool {
        guard let framework = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY) else { return false }
        defer { dlclose(framework) }
        guard let symbol = dlsym(framework, "MRMediaRemoteSendCommand") else { return false }
        typealias SendCommand = @convention(c) (UInt32, CFDictionary?) -> Bool
        return unsafeBitCast(symbol, to: SendCommand.self)(play ? 0 : 1, nil)
    }
}
