import Foundation

/// Tier A: whole-command rules for catalog workflows.
///
/// A rule is a template over the normalized words, matched against the whole command:
/// - a word matches itself; `a|b` matches either, `go_to|visit` a pair of words or one; a trailing `?` makes it optional (`the?`, `my|the?`);
/// - `{slot}` takes one or more words into the catalog slot of that name; a typed slot (an ordinal, a date)
///   only takes words of its type, `{slot:a|b}` only those words;
/// - `=> name=value, …` sets slots the words imply ("next tab" => direction=next).
/// A workflow without slots also matches any of its own catalog examples word for word.
enum RouterRules {
    static let templates: [String: [String]] = [
        // Apps and windows
        "app.open": ["open|launch|start {app}", "open|launch|start the {app} app"],
        "app.switch": ["switch|go to {app}", "switch to the {app} app", "bring up {app}"],
        "app.quit": ["quit|close {app}", "quit|close the {app} app"],
        "app.previous": ["switch|go back to the last|previous app", "last|previous app"],
        "app.hide": ["hide this|the app|application", "hide the current app|application", "hide the app in front"],
        "app.others": ["hide all other apps|windows", "hide everything else"],
        "app.window": ["switch|go to the {title} window", "bring the? {title} window to the front", "show the window titled|called|named {title}"],
        "app.close": ["close this|the window", "close the current|front window", "close window"],
        "app.minimize": ["minimize", "minimize this|the window", "minimize this"],
        "app.restore": ["restore|unminimize the? {title} window", "unminimize {title}"],
        "app.full": ["go|enter full screen", "full screen", "make this|the window full screen"],
        "app.exit": ["exit|leave full screen", "get out of full screen"],
        "app.tile": ["tile|snap|move|put this|the? window? to|on the {side:left|right} half|side?", "tile|snap this|the? window? {side:left|right}"],
        "app.center": ["center this|the window", "center the window on the screen"],
        "app.mission": ["show|open mission control", "mission control"],
        "app.desktop": ["show|reveal the|my desktop"],
        "app.space": ["next space => direction=right", "previous space => direction=left", "move one space {direction:left|right}", "switch to the desktop|space on the {direction:left|right}"],
        "app.space_number": ["switch|go to desktop|space {index}", "take me to desktop|space {index}"],

        // Browser
        "web.new": ["new tab", "open a|another new? tab", "new browser tab", "open a new browser tab"],
        "web.close": ["close this|the|my current? tab", "close tab", "close the current browser? tab"],
        "web.reopen": ["reopen the last|closed tab", "reopen closed tab", "reopen the tab i closed"],
        "web.cycle": ["next tab => direction=next", "previous tab => direction=previous",
                      "switch|go to the next tab => direction=next", "switch|go to the previous tab => direction=previous",
                      "go back one tab => direction=previous", "go forward one tab => direction=next"],
        "web.number": ["switch|go to tab number? {index}", "show tab number? {index}", "switch|go to the {index} tab"],
        "web.title": ["switch|go to the|my? {title} tab", "bring up the tab called|named|titled {title}", "switch|go to the tab called|named|titled {title}"],
        "web.window": ["new browser window", "open a new browser window"],
        "web.back": ["go back", "back", "go back a|one page", "back one page", "go to the previous page"],
        "web.forward": ["go forward", "forward", "go forward a|one page", "forward one page", "go to the next page"],
        "web.reload": ["reload|refresh", "reload|refresh this|the page|tab", "reload|refresh the browser tab"],
        "web.visit": ["go_to|visit|open {domain}", "go_to|visit|open the website {domain}"],
        "web.address": ["focus the address|url|location bar|field", "select the url|address"],
        "web.url": ["copy this|the page? link|url|address", "copy the url|link of this page"],
        "web.bookmark": ["bookmark this page?", "add a bookmark here?"],
        "web.history": ["show|open my? browsing|browser history"],
        "web.downloads": ["show|open my? browser downloads"],
        "web.find": ["find {query} on|in this page", "search this page for {query}", "look for {query} on this page", "find on page {query}"],
        "web.match": ["next match => direction=next", "previous match => direction=previous"],
        "web.scroll": ["scroll {direction:up|down}", "scroll {direction:up|down} a|one page|screen", "page {direction:up|down}", "go {direction:up|down} one|a screen|page"],
        "web.edge": ["go|scroll|jump to the {edge:top|bottom} of? this|the? page?", "scroll all the way down => edge=bottom", "scroll all the way up => edge=top",
                     "scroll to the {edge:top|bottom}"],
        "web.zoom": ["zoom {direction:in|out}", "zoom {direction:in|out} one step", "make this page bigger|larger => direction=in", "make this page smaller => direction=out"],
        "web.reset": ["reset zoom", "reset the zoom", "actual size"],
        "web.link": ["click|open|follow the {label} link", "follow the link named|called {label}"],
        "web.button": ["click|press|tap the {label} button", "click|tap {label}"],
        "web.fill": ["type|enter|put|write {text} in|into the {label} box|field", "fill in|out {label} with {text}", "set the {label} field|box to {text}"],
        "web.option": ["choose|pick|select {option} from|in the? {label}"],
        "web.tick": ["tick {label}", "tick|check the {label} box|checkbox"],
        "web.ordinal": ["pick|choose|select the {index} one|option|item?"],

        // Web search and video
        "google.search": ["google {query}", "search google for {query}", "google search for? {query}", "look up {query} on google"],
        "google.first": ["open the? first result|link"],
        "google.lucky": ["google {query} and|then open the? first result|link", "search google for {query} and|then open the? first result|link"],
        "google.nth": ["google {query} and|then open the? {index} result|link", "search google for {query} and|then open the? {index} result|link",
                       "google {query} and|then open result|link {index}", "search google for {query} and|then open result|link {index}"],
        "google.images": ["google images of|for {query}", "search google images for {query}", "look up {query} pictures|images|photos on google"],
        "yt.search": ["search youtube for {query}", "look_up|find {query} on youtube"],
        "yt.play": ["play {query} on youtube", "search youtube for {query} and|then play the first video"],
        "yt.channel": ["open|go_to|find {creator} youtube channel", "open|go_to|find the {creator} channel on youtube", "open|go_to|find {creator} channel on youtube"],
        "yt.views": ["play|show|open|find the most popular|viewed {query} video on youtube"],
        "yt.top": ["go_to|open {creator} youtube channel and|then find the most popular video and open|play it", "play the top video from {creator} youtube channel"],
        "yt.pause": ["pause youtube", "pause the video"],
        "yt.resume": ["resume this|the video", "unpause youtube", "resume youtube"],
        "yt.captions": ["turn_on|enable captions|subtitles", "show subtitles|captions on youtube"],

        // Music
        "spotify.play": ["play {track} on|in spotify", "put on {track} on|in spotify"],
        "spotify.search": ["search spotify for {query}", "find|look_up {query} on|in spotify"],
        "spotify.pause": ["pause spotify", "pause music|playback on spotify"],
        "spotify.resume": ["resume spotify", "resume playback|music on spotify"],
        "spotify.next": ["next song|track on|in spotify", "skip this song|track on|in spotify", "play the next track|song on|in spotify"],
        "spotify.previous": ["previous song|track on|in spotify", "play the previous track|song on|in spotify"],
        "spotify.playlist": ["play my {playlist} playlist on|in spotify", "put on my spotify playlist called {playlist}"],
        "music.play": ["play {track} in|on apple music", "play the song {track} in|on music"],
        "music.pause": ["pause apple music"],
        "music.resume": ["resume|unpause apple music"],

        // Notes and reminders
        "note.new": ["create|make|start a new? note called|named|titled {title}"],
        "note.capture": ["take a note that|saying {text}", "make a note saying|that {text}", "write down {text} in notes", "note that {text}"],
        "note.open": ["open the {title} note", "show|open my note called|named {title}"],
        "note.folder": ["make|create|add a notes folder called|named {name}", "make|create|add a folder called|named {name} to|in notes"],
        "note.search": ["search notes for {query}"],
        "rem.add": ["remind me to {text}", "add {text} to reminders", "make|create a reminder to {text}"],
        "rem.due": ["remind me to {text} {datetime}", "{datetime} remind me to {text}", "remind me {datetime} to {text}"],
        "rem.repeat": ["remind me to {text} {recurrence:daily|weekly|monthly|yearly|every_day|every_week|every_month|every_year} starting {datetime}"],
        "rem.list": ["add {text} to my {list} list"],

        // Calendar, mail, chat
        "cal.today": ["show my calendar for today", "what's on my calendar today"],
        "cal.date": ["show my calendar for|on {date}", "go to {date} in calendar", "open my calendar on|for {date}"],
        "cal.next": ["what's my next meeting", "show my next meeting|event"],
        "mail.search": ["search mail for {query}", "find emails about {query}"],
        "mail.from": ["show|find emails|mail from {person}"],
        "gmail.search": ["search gmail for {query}", "look up {query} in gmail"],
        "gmail.from": ["show gmail from {person}", "look_up|find {person} emails in gmail", "find messages|emails from {person} in gmail"],
        "gmail.attachments": ["search gmail for {query} with attachments", "find gmail attachments about {query}"],
        "msg.chat": ["open my chat with {person} in messages", "open my conversation with {person}"],
        "slack.channel": ["go_to|open the {channel} channel in|on slack", "open slack {channel}", "switch to {channel} in slack"],
        "slack.dm": ["open my slack chat with {person}", "show my slack conversation with {person}"],
        "slack.search": ["search slack for {query}"],

        // Text and clipboard
        "edit.type": ["type {text}", "write {text}", "enter {text}"],
        "edit.dictate": ["dictate {text}", "take dictation {text}"],
        "edit.replace": ["replace the selection with {text}", "change this|the selected|highlighted text|word to {text}"],
        "edit.select": ["select all", "select everything", "highlight everything here?", "select the whole document"],
        "edit.phrase": ["select the words|phrase {query}", "highlight the phrase|words {query}"],
        "edit.line": ["select this|the current line"],
        "edit.copy": ["copy", "copy this|that|it", "copy this|the selection", "copy the selected text"],
        "edit.cut": ["cut", "cut this|that|it", "cut the selected text|selection"],
        "edit.paste": ["paste", "paste here|it|that", "paste it here"],
        "edit.plain": ["paste as plain text", "paste without formatting", "paste and match style"],
        "edit.undo": ["undo", "undo that|this", "undo that change", "undo the last change"],
        "edit.redo": ["redo", "redo that|this", "redo the last change"],
        "edit.bold": ["make this|it|the selection bold", "bold this|it|the selection"],
        "edit.italic": ["italicize this|it|the selection", "make this|it italic"],
        "edit.save": ["save", "save this document|file", "save my changes", "save the current file|document"],
        "edit.find": ["find {query} in this document|file", "search the|this document|file for {query}"],
        "edit.return": ["press|hit enter|return", "press|hit the enter|return key"],

        // Files
        "file.place": ["open|show|go_to my? {place}", "open|show|go_to my|the? {place} folder"],
        "file.folder": ["open the|my? {folder} folder", "open the folder called|named {folder}"],
        "file.open": ["open the|my? {file} file|document", "open my file|document called|named {file}"],
        "file.photo": ["open the|my? {image} photo|picture|image", "open my image|photo|picture called|named {image}"],
        "file.reveal": ["show {file} in finder", "reveal {file} in finder", "find the file called|named {file}"],
        "file.group": ["put these into|in a new? folder called|named {name}", "make|create a folder called|named {name} out of these"],
        "file.new": ["make|create|add a new? folder called|named {name}"],
        "file.recent": ["open|show recents", "show me recent files"],

        // System
        "sys.volume": ["set|put the? volume|sound to|at {percent}", "set|put the? system volume to|at {percent}"],
        "sys.adjust": ["turn it|the_volume|the_sound up => direction=up", "turn it|the_volume|the_sound down => direction=down",
                       "turn {direction:up|down} the volume|sound", "volume {direction:up|down}", "raise the system? volume => direction=up",
                       "lower the system? volume => direction=down"],
        "sys.mute": ["mute my|the mac|sound|volume => state=off", "unmute my|the mac|sound|volume => state=on", "unmute system sound => state=on"],
        "sys.brightness": ["set|put the? screen? brightness to|at {percent}"],
        "sys.focus": ["turn {state:on|off} do not disturb => focus=Do Not Disturb", "{state:enable|disable} do not disturb => focus=Do Not Disturb"],
        "sys.wifi": ["turn {state:on|off} the? wifi", "turn the? wifi {state:on|off}", "{state:enable|disable} wifi"],
        "sys.bluetooth": ["turn {state:on|off} bluetooth", "turn bluetooth {state:on|off}", "{state:enable|disable} bluetooth"],
        "sys.dark": ["turn {state:on|off} dark mode", "switch to dark mode => state=on", "switch to light mode => state=off"],
        "sys.lock": ["lock my|the mac|screen|computer"],
        "settings.pane": ["open|show {pane} settings", "go to {pane} settings", "show me {pane} in system settings"],

        // Capture, timers, documents, places
        "capture.screen": ["take a screenshot", "screenshot", "take a screen shot", "screenshot the screen"],
        "capture.record": ["start recording my|the screen", "record my|the screen"],
        "timer.start": ["set|start a timer for {duration}", "start a {duration} timer", "count down {duration}"],
        "timer.cancel": ["cancel my|the timer", "stop the countdown|timer"],
        "pdf.page": ["go|jump to page {index} in preview", "go|jump to pdf page {index}"],
        "code.line": ["go|jump to line {index} in vs code", "go|jump to line {index}"],
        "weather.now": ["what's the weather in {location}", "check {location} weather", "weather in {location}"],
        "maps.nearby": ["find|show {query} near me", "find|show {query} near me in maps", "show nearby {query}"],
        "sheets.goto": ["select|highlight {range} in sheets", "jump to {range} in sheets"],
        "maps.search": ["find|show {location} in|on maps"],
        "maps.route": ["show|give_me {mode:driving|walking|transit} directions to {location}"],
    ]

    /// Folders Finder opens by name. Other names are left to the folder workflow.
    static let places: Set<String> = ["downloads", "documents", "desktop", "applications", "home", "pictures", "music", "movies", "icloud drive"]
}

/// One compiled template.
struct RouterRule: Sendable {
    let id: String
    let regex: NSRegularExpression
    /// Slot names in the order of the regex's groups.
    let groups: [String]
    let fixed: [String: String]
    /// Fixed words it needs: more of them makes it more specific than another rule that also matches.
    let literals: Int
    /// The catalog example it came from, for leave-one-out testing; nil for a written template.
    let example: Int?

    static func compile(id: String, template: String, entry: WorkflowCatalog.Entry?, example: Int? = nil) -> RouterRule? {
        let halves = template.components(separatedBy: "=>")
        var fixed: [String: String] = [:]
        if halves.count > 1 {
            for pair in halves[1].split(separator: ",") {
                let kv = pair.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                if kv.count == 2 { fixed[kv[0]] = kv[1] }
            }
        }
        var pattern = "^", groups: [String] = [], literals = 0
        for part in halves[0].split(separator: " ").map(String.init) {
            if part.hasPrefix("{"), part.hasSuffix("}") {
                let inner = part.dropFirst().dropLast().split(separator: ":", maxSplits: 1).map(String.init)
                let name = inner[0]
                groups.append(name)
                if inner.count > 1 {
                    pattern += "((?:" + inner[1].split(separator: "|").map { NSRegularExpression.escapedPattern(for: $0.replacingOccurrences(of: "_", with: " ")) }.joined(separator: "|") + ") )"
                } else if let type = entry?.slotType(name), let words = SlotResolver.vocabulary(type) {
                    let alternatives = words.map { $0.contains("\\") ? $0 : NSRegularExpression.escapedPattern(for: $0) }.sorted { $0.count > $1.count }
                    pattern += "((?:(?:" + alternatives.joined(separator: "|") + ") )+?)"
                } else {
                    pattern += "((?:\\S+ )+?)"
                }
                continue
            }
            let optional = part.hasSuffix("?") && part.count > 1
            let word = optional ? String(part.dropLast()) : part
            let alternatives = word.split(separator: "|").map { NSRegularExpression.escapedPattern(for: $0.replacingOccurrences(of: "_", with: " ")) }
            let piece = "(?:" + alternatives.joined(separator: "|") + ") "
            pattern += optional ? "(?:" + piece + ")?" : piece
            if !optional { literals += 1 }
        }
        pattern += "$"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        return RouterRule(id: id, regex: regex, groups: groups, fixed: fixed, literals: literals, example: example)
    }

    /// Words that ask for this workflow with these slots, from its first rule that fits them: how a plan's step is said
    /// to a route that takes words. Slot values are the user's own words; the rest are the template's.
    static func say(id: String, slots: [String: String]) -> String? {
        for template in RouterRules.templates[id] ?? [] {
            let halves = template.components(separatedBy: "=>")
            var fixed: [String: String] = [:]
            if halves.count > 1 {
                for pair in halves[1].split(separator: ",") {
                    let kv = pair.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                    if kv.count == 2 { fixed[kv[0]] = kv[1] }
                }
            }
            guard fixed.allSatisfy({ slots[$0.key] == $0.value }) else { continue }
            var words: [String] = [], ok = true, used: Set<String> = Set(fixed.keys)
            for part in halves[0].split(separator: " ").map(String.init) {
                if part.hasPrefix("{"), part.hasSuffix("}") {
                    let name = String(part.dropFirst().dropLast().split(separator: ":")[0])
                    guard let value = slots[name] else { ok = false; break }
                    words.append(value); used.insert(name)
                } else if !(part.hasSuffix("?") && part.count > 1) {
                    words.append(String(part.split(separator: "|")[0]).replacingOccurrences(of: "_", with: " "))
                }
            }
            if ok, used.isSuperset(of: slots.keys) { return words.joined(separator: " ") }
        }
        return nil
    }
}
