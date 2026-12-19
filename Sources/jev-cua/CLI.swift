import Foundation

/// Minimal argument parsing: `jev-cua <command> [--flag] [--option value|--option=value]`.
struct Args {
    let command: String?
    private(set) var flags: Set<String> = []
    private(set) var options: [String: String] = [:]
    private(set) var positional: [String] = []

    init(_ argv: [String]) {
        var tokens = argv[...]
        command = tokens.first.flatMap { $0.hasPrefix("-") ? nil : $0 }
        if command != nil { tokens = tokens.dropFirst() }
        while let t = tokens.first {
            tokens = tokens.dropFirst()
            guard t.hasPrefix("--") else { positional.append(t); continue }
            let body = t.dropFirst(2)
            if let eq = body.firstIndex(of: "=") {
                options[String(body[..<eq])] = String(body[body.index(after: eq)...])
            } else if let next = tokens.first, !next.hasPrefix("--") {
                options[String(body)] = next
                tokens = tokens.dropFirst()
            } else {
                flags.insert(String(body))
            }
        }
    }

    func flag(_ name: String) -> Bool { flags.contains(name) || options[name] == "true" }
    func string(_ name: String) -> String? { options[name] }
    func int(_ name: String, default d: Int) -> Int { options[name].flatMap(Int.init) ?? d }
    func float(_ name: String, default d: Float) -> Float { options[name].flatMap(Float.init) ?? d }
}

struct UsageError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

enum Usage {
    static let text = """
    jev-cua — voice-driven Mac computer use on TypeSafe Jev

    commands:
      recordings [--export]          count recorded steps and matches, or emit decision batches as JSON lines
      doctor [--prompt] [--live]      permissions, speech model, key; --prompt requests grants,
                                      --live sends one Noul to the pinned model
      models                          list models the account can use
      speech-probe [--provider P] [--seconds N] [--level-threshold F] [--commit-after-ms N] [--quiet-ms N] [--quiet]
                                      measure a recognizer's partial cadence with real audio;
                                      P = transcriber | transcriber-fast | dictation | sfspeech
      say "<command>" [--step] [--dry-run] [--redact] [--no-cache]
      ask "<request>" [--models-dir D] one request down the agent panel's path with the local model, always a dry
                                      run; prints the plan, and fails if the model was never asked
      goal "<goal>" [--dry-run] [--max-steps N] [--no-escalation] [--no-intake] [--redact] [--no-cache]
                                      goal mode: observe → decide → act → verify loop with Jev's gates; the planner and
                                      writer escalate to ANTHROPIC_API_KEY's model behind a budget (Phase 6)
      goals <suite.json> [--runs N] [--only <text>] [--no-escalation]
                                      Phase 6 acceptance: every workflow and phrasing N times, evidence checked after each run
      run [--provider dictation|sfspeech] [--ui notch|pill] [--hotkey ctrl+shift+space] [--hold-to-talk|--always-on] [--dry-run] [--speak|--no-speak] [--no-overlay] [--redact] [--no-cache] [--quiet] [--panel]
                                      live voice control: notch overlay (or pill), status-bar item, spoken feedback;
                                      hold Control+Fn to talk by default. Control+Fn+Space toggles Always on in the notch.
                                      mouse to the top-left corner stops, "stop" cancels, "what can I say?" shows examples
                                      --panel: the agent panel, for typed and spoken requests; the app opens this way (TESTING.md)
      ui-preview [--ui notch|pill] [--out D] [--hold S]
                                      drive the overlay through scripted states and write a PNG per state
      replay runs/<ts> [--json]       re-run the policy over a run's logged answers with the current
                                      thresholds and diff the decisions (exit 2 on any change)
      trials runs/<ts> [runs/<ts2>…] [--script F]   score a live run against fixtures/trials/phase3.json (fires, false fires, latencies)
      ax [--app <name>] [--walk] [--json] [--depth N] [--max N] [--whole-app]
                                      dump an app's accessibility tree; --walk runs the perception walk,
                                      --walk --json writes a target-fixture skeleton for lab --targets
                                      run one typed command through perception, Jev, policy, executor,
                                      verification, and the run log; --step pauses before each action
      perceive [--seconds N] [--json]
                                      read-only: capture, accessibility and text recognition merged into one
                                      element list, with time and memory; nothing is saved or sent
      perceive --fixtures <dir>       the same over recorded screens, with list quality; needs no permissions
      perceive --record <dir> [--app <name>]
      perceive --check-hidden <word> [--check-seen <word>]   live check that a private window stays out; for a test Mac
                                      save one app's window (tree and picture) as a fixture. It holds whatever is on
                                      screen: record on a clean Mac only
      lab [--fixtures F] [--heldout H] [--cache C] [--no-live] [--installed-apps] [--targets <file|dir>]
                                      Phase 1 decision lab: every word prefix of every fixture through
                                      the questions and the policy; answers cached in C
      local-model [--runs N] [--cases F] [--model D] [--adapter D|none] [--python P] [--helper F] [--gap-ms N] [--keydown] [--timeline] [--json]
                                      time the on-device planner model: cold load, first token and whole answer over N
                                      requests (default 50), a cancel, and memory. Nothing is sent anywhere and nothing acts.
                                      --gap-ms waits between requests, as real use does; --keydown prewarms after each wait
      picker-score <testset.jsonl> [--model D] [--threshold F] [--planner] [--cpu] [--json] [--wrong F]
      live-bench [--model D] [--word-ms N] [--check]   live mode in a dry run: early starts and key-release-to-decision ms
                                      score the trained command picker as the app decides, with no screen, no clicks
                                      and no hosted calls; prints the share decided on the Mac and the decide time
      brain-check [--provider gemini|openai] [--together] [--drop] [--stop] [--dry] [--wrong] [--send]   the live brain from end to end
                                      against a fake model on this Mac and a screen in memory: no key, no network, no clicks
      brain-trial [--model all|gemini-4-live|gemini-live-1|gpt-realtime-2.1] [--real --max-usd N]   20 two and three step requests
                                      on made-up screens, for each model: first action, time per step, jobs finished, cost.
                                      A rehearsal without --real. With it, your saved keys are used and it stops before N dollars
      help

    Outside a virtual machine started with SPACEWALK_LIVE_INPUT=vm-only, say, goal and run are a dry run, and goals and sessions refuse to start.
    With run --panel, the Live actions item in the menu bar lets the panel act for real until you turn it off or quit.
    global: --cwd <dir>             run as if started in <dir> (used by scripts/app-run.sh)
            --jev-endpoint E        typesafe (default) or gateway, this run only, over JEV_ENDPOINT

    environment (.env): TYPESAFE_API_KEY for the direct endpoint; JEV_ENDPOINT=gateway with
      AI_GATEWAY_API_KEY (or VERCEL_OIDC_TOKEN) to serve Jev through Vercel AI Gateway, and
      JEV_GATEWAY_MODEL to override its model (default typesafe-ai/jev)
    """
}
