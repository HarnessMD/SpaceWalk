import Foundation

extension SystemWorkflow {
    public static func match(_ raw: String) -> Self? {
        parse(SpokenCommand.shortcut(raw))
    }

    // Called by SpokenCommand without recursing into shortcut().
    static func parse(_ request: String) -> Self? {
        let command = request.trimmingCharacters(in: CharacterSet(charactersIn: ".,?! "))
        let key = command.lowercased().replacingOccurrences(of: "’", with: "'")
        switch key {
        case "turn it down", "turn the volume down", "turn down the volume", "turn down the sound", "lower the system volume", "volume down": return .adjust(.down)
        case "turn it up", "turn the volume up", "turn up the volume", "turn up the sound", "raise the system volume", "volume up": return .adjust(.up)
        case "mute my mac", "mute the sound", "mute system sound", "mute the volume": return .mute(.off)
        case "unmute my mac", "unmute system sound", "turn the sound back on", "unmute the sound": return .mute(.on)
        case "dim the display to half brightness": return .brightness(50)
        case "switch to dark mode", "use dark appearance": return .dark(.on)
        case "switch to light mode", "use light appearance": return .dark(.off)
        case "what's my battery level", "what is my battery level", "how much charge is left", "check my battery percentage", "battery level": return .battery
        case "go back to the previous app", "switch to the previous app", "switch to previous app",
             "go back to the last app", "switch to last app", "switch to the last app",
             "previous app", "last app": return .previousApp
        case "lock the mac", "lock my computer", "lock my mac", "lock the screen", "lock this computer", "lock screen", "lock my screen": return .lock
        case "put my mac to sleep", "sleep the computer", "put this laptop to sleep", "sleep my mac": return .sleep
        case "hide this app", "hide the current application", "hide the app in front", "hide the current app": return .hide
        case "close this window", "close window", "close the window", "dismiss the current window", "close the front window": return .close
        case "minimize", "minimize this window", "minimize the window", "put this window in the dock": return .minimize
        case "enter full screen", "go full screen", "full screen", "fill the screen with this window": return .full
        case "exit full screen", "leave full screen", "take this out of full screen": return .exit
        case "center this window", "put this in the middle of the screen", "move the window to the center": return .center
        case "show mission control", "show all my windows", "open mission control", "mission control": return .mission
        case "next space", "move one space right", "switch to the desktop on the right": return .space(.right)
        case "previous space", "move one space left", "switch to the desktop on the left": return .space(.left)
        case "open spotlight", "bring up spotlight search", "show spotlight": return .spotlight
        case "take a screenshot", "take a screen shot", "capture my screens", "screenshot the whole display", "screenshot": return .screen
        case "copy a screenshot to the clipboard", "capture my screen to the clipboard", "put a full screenshot on my clipboard": return .copyScreen
        case "let me select a screenshot area", "open the screenshot crosshair", "start a region screenshot selection": return .area
        case "show screenshot options", "open screen capture controls", "bring up the recording toolbar": return .options
        case "start recording my screen", "record the entire display", "start a full screen recording", "record my screen": return .record
        case "stop the screen recording", "finish recording my screen", "end the screen capture recording", "stop recording my screen": return .stop
        case "cut this", "cut the selected text", "move these words to the clipboard": return .cut
        case "paste without formatting", "paste as plain text", "paste and match style": return .plain
        case "show keyboard shortcuts in settings", "open keyboard shortcut preferences", "take me to the shortcut settings for my keyboard": return .shortcuts
        case "show storage settings", "what's taking up space on my mac", "open the storage breakdown": return .storage
        case "check for macos updates", "show software update settings", "see if my mac has updates": return .updates
        case "show login items", "open startup app settings", "show what starts when i log in": return .login
        default: break
        }

        guard let first = key.split(separator: " ", maxSplits: 1).first,
              ["put", "set", "turn", "enable", "disable", "switch", "send", "use", "tile", "snap", "move", "bring", "show",
               "restore", "unminimize", "search", "look", "find", "convert", "what's", "take", "capture", "screenshot", "open", "go"].contains(first),
              command.count <= 512, command.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        func parts(_ pattern: String) -> [String]? {
            guard let regex = try? NSRegularExpression(pattern: "^(?:" + pattern + ")$", options: .caseInsensitive),
                  let match = regex.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)) else { return nil }
            return (1..<match.numberOfRanges).compactMap { Range(match.range(at: $0), in: command).map { String(command[$0]) } }
        }
        if let p = parts(#"(?:put|set) (?:the )?(?:system |screen |display )?(brightness|volume|sound) (?:to|at) (.+?)(?: ?%| percent)?"#),
           let n = number(p[1]), (0...100).contains(n) {
            return p[0].lowercased() == "brightness" ? .brightness(n) : .volume(n)
        }
        if let p = parts(#"(?:turn on|enable|set) (do not disturb|.+? focus) for (.+?) (hours?|minutes?)"#),
           let n = number(p[1]), (1...1440).contains(n) {
            let seconds = n * (p[2].lowercased().hasPrefix("h") ? 3600 : 60)
            return seconds <= 86400 ? .timed(p[0], seconds) : nil
        }
        if let p = parts(#"(?:turn|switch) (on|off) (.+)|(enable|disable) (.+)"#) ??
            parts(#"(?:turn|switch) (.+?) (?:back )?(on|off)"#).map({ [$0[1], $0[0]] }) {
            let state: State = ["on", "enable"].contains(p[0].lowercased()) ? .on : .off
            let target = p[1].lowercased()
            switch target {
            case "wi-fi", "wi‑fi", "wifi", "wi fi", "wireless networking": return .wifi(state)
            case "bluetooth": return .bluetooth(state)
            case "dark mode": return .dark(state)
            case "do not disturb": return .focus("Do Not Disturb", state)
            default: if target.hasSuffix(" focus") { return .focus(p[1], state) }
            }
        }
        if let p = parts(#"(?:send audio|switch speakers) to (?:my )?(.+)"#) ?? parts("use (.+) for sound") { return .audio(p[0]) }
        if let p = parts(#"(?:tile|snap|move) (?:this |the )?(?:window )?(?:(?:on|to) the )?(left|right)(?: half| side)?"#) {
            return .tile(p[0].lowercased() == "left" ? .left : .right)
        }
        if let p = parts("switch to (?:the )?(.+) window|bring (.+?) (?:window )?to the front|show the window (?:titled|called) (.+)") { return .window(p[0]) }
        if let p = parts("restore (?:the )?(.+) window|unminimize (.+)|bring (.+) back from the dock") { return .restore(p[0]) }
        if let p = parts("search spotlight for (.+)|(?:look up|find) (.+) (?:in|using) spotlight") { return .query(p[0]) }
        if let p = parts(#"(?:convert|what['’]s|use spotlight to convert) (.+?) (\w+) (?:to|in) (\w+)(?: in spotlight)?"#),
           key.contains("spotlight"), let n = Double(p[0]) ?? number(p[0]).map(Double.init), n.isFinite { return .convert(n, p[1], p[2]) }
        if let p = parts(#"(?:find|show) (pdfs|images|presentations) (?:from|created) (yesterday|today|last \w+|this week)"#) { return .kind(p[0], p[1]) }
        if let p = parts(#"show this week['’]s (pdfs|images|presentations)"#) { return .kind(p[0], "this week") }
        if let p = parts("take a screenshot of (?:the )?(.+) window|capture just the (.+) window|screenshot the window called (.+)") { return .captureWindow(p[0]) }
        if let p = parts("search slack for (.+)|look up (.+) in slack|find slack messages about (.+)") { return .search(p[0]) }
        if let p = parts("(?:open|show) (?:my )?slack (?:chat|conversation|dm) with (.+)|go to (.+)['’]s direct messages in slack") { return .dm(p[0]) }
        if let p = parts("(?:go|switch) to (?:the )?#?(.+?)(?: channel)? in slack|open slack (?:channel )?#?([a-z0-9_.-]+)") { return .channel(p[0]) }
        if let p = parts("(?:show|open) (?:the )?(.+) permissions(?: list)?") { return .privacy(p[0]) }
        if let p = parts("show me (.+) in system settings|(?:open|show|go to) (.+) settings") {
            return Self(id: "settings.pane", slots: ["pane": p[0]])
        }
        return nil
    }

    private static func number(_ raw: String) -> Int? {
        let value = raw.lowercased()
        if ["a", "an"].contains(value) { return 1 }
        if let n = Int(value) { return n }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .spellOut
        guard let n = formatter.number(from: value), n.doubleValue == Double(n.intValue),
              formatter.string(from: n)?.replacingOccurrences(of: "-", with: " ") == value.replacingOccurrences(of: "-", with: " ") else { return nil }
        return n.intValue
    }
}
