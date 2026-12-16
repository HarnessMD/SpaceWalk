import SwiftUI

@MainActor public protocol VisionCommands {
    func allowForSession()
    func guideInstead()
    func stopAll()
}

/// The host starts with no permission. Closing or ignoring this view grants none.
public struct VisionConsent: View {
    private let commands: any VisionCommands
    private let provider: String
    @State private var resolved = false

    public init(provider: String, commands: any VisionCommands) {
        self.provider = provider
        self.commands = commands
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Allow hosted vision?", systemImage: "cloud")
                .font(.title2.bold())
            Text("When local vision is unsure, SpaceWalk can send one masked screenshot per fallback to \(provider) for this session. You can revoke access in the panel.")
                .fixedSize(horizontal: false, vertical: true)
            Button("Allow for this session") { resolve(commands.allowForSession) }
            Button("Not now, guide me instead") { resolve(commands.guideInstead) }
            Button("Stop all", role: .destructive) { resolve(commands.stopAll) }
        }
        .disabled(resolved)
        .padding(20).frame(width: 420, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 18))
    }

    private func resolve(_ action: () -> Void) {
        guard !resolved else { return }
        resolved = true
        action()
    }
}

#if DEBUG
struct VisionConsentPreviews: PreviewProvider {
    struct Sample: VisionCommands {
        func allowForSession() {}
        func guideInstead() {}
        func stopAll() {}
    }

    static var previews: some View { VisionConsent(provider: "Example", commands: Sample()) }
}
#endif
