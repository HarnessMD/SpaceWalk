import Foundation
import JevCore
import SwiftUI

private extension Decision2Model {
    /// Snapshot estimates from Decision2ModelStore. The compiled cache is separate.
    var downloadSize: String {
        switch self {
        case .eos: "1.4 GB"
        case .kai: "1.1 GB"
        }
    }
}

extension LocalModelPreparationState {
    /// The host must check this at the global push-to-talk shortcut too.
    public var allowsLocalPushToTalk: Bool { self == .ready }

    var startupTitle: String {
        switch self {
        case .notInstalled: "Local model not installed"
        case .compilingModel, .loading, .warmingUp: "Preparing the local model"
        case .ready: "Local model ready"
        case .failed: "Local model unavailable"
        }
    }

    /// SwiftUI cancels the pending announcement on a title change or dismissal.
    func startupAnnouncement(afterNotice: Bool) async -> String? {
        switch self {
        case .compilingModel, .loading, .warmingUp:
            do { try await Task.sleep(for: .seconds(1)) }
            catch { return nil }
        case .ready where !afterNotice:
            return nil
        default: break
        }
        return Task.isCancelled ? nil : startupTitle
    }

    func startupDetail(
        model: Decision2Model = .eos,
        error: (any Error)? = nil,
        shortcut: PushToTalkShortcut = .defaultShortcut
    ) -> String {
        switch self {
        case .notInstalled:
            return "Set up downloads the model once (about \(model.downloadSize)). It runs for free on this Mac."
        case .failed:
            return Self.failureReason(error, model: model) + " Try again, or choose a hosted model in Settings."
        case .compilingModel, .loading, .warmingUp:
            return "First setup can take a few minutes. When ready, type a command or hold \(shortcut.display) to talk."
        case .ready: return ""
        }
    }

    // Only fixed, user-facing sentences may leave this function.
    private static func failureReason(_ error: (any Error)?, model: Decision2Model) -> String {
        let cocoa = error as? CocoaError
        let posix = (error as? POSIXError) ?? (cocoa?.underlying as? POSIXError)
        if cocoa?.code == .fileWriteOutOfSpace || posix?.code == .ENOSPC {
            return "Free up disk space. The download needs about \(model.downloadSize) and setup needs extra space."
        }
        if posix?.code == .ENOMEM {
            return "There isn’t enough free memory."
        }
        return "SpaceWalk couldn’t load the model."
    }
}

/// Wrap the local panel at startup only. The host owns setup, retries and microphone access.
/// Keep the draft outside this view and never replace Stop during an active task.
public struct LocalModelStartup<Content: View>: View {
    let state: LocalModelPreparationState
    let detail: String
    let shortcut: PushToTalkShortcut
    let setup: () -> Void
    let retry: () -> Void
    let content: () -> Content
    @State private var announcedStartup = false
    @Environment(\.accessibilityReduceMotion) private var reduced

    public init(state: LocalModelPreparationState, model: Decision2Model = .eos,
                error: (any Error)? = nil,
                shortcut: PushToTalkShortcut = .defaultShortcut,
                setup: @escaping () -> Void,
                retry: @escaping () -> Void, @ViewBuilder content: @escaping () -> Content) {
        self.state = state
        self.shortcut = shortcut
        self.detail = state.startupDetail(model: model, error: error, shortcut: shortcut)
        self.setup = setup
        self.retry = retry
        self.content = content
    }

    public var body: some View {
        Group {
            if state.allowsLocalPushToTalk {
                content()
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Label("SpaceWalk", systemImage: "cursorarrow.rays").font(.headline)
                    HStack(spacing: 12) {
                        indicator.accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(state.startupTitle).font(.title3.bold())
                            Text(detail).fixedSize(horizontal: false, vertical: true)
                                .accessibilityLabel(detail.replacingOccurrences(of: shortcut.display, with: shortcut.spoken))
                        }
                        Spacer(minLength: 0)
                        if state == .notInstalled {
                            Button("Set up", action: setup).accessibilityLabel("Set up the local model")
                        } else if state == .failed {
                            Button("Try again", action: retry).accessibilityLabel("Retry local model preparation")
                        }
                    }
                }
                .padding(18).frame(width: 470, alignment: .leading)
                .background(.background, in: RoundedRectangle(cornerRadius: 20))
                .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(.secondary.opacity(0.4)))
            }
        }
        .task(id: state.startupTitle) {
            guard let message = await state.startupAnnouncement(afterNotice: announcedStartup),
                  !Task.isCancelled else { return }
            announcedStartup = !state.allowsLocalPushToTalk
            AccessibilityNotification.Announcement(message).post()
        }
    }

    @ViewBuilder private var indicator: some View {
        switch state {
        case .notInstalled: Image(systemName: "internaldrive")
        case .failed: Image(systemName: "exclamationmark.triangle")
        case .compilingModel, .loading, .warmingUp:
            if reduced {
                Image(systemName: "hourglass")
            } else {
                ProgressView().controlSize(.small)
            }
        case .ready: EmptyView()
        }
    }
}

#if DEBUG
struct LocalModelStartupPreviews: PreviewProvider {
    static var previews: some View {
        VStack {
            ForEach([LocalModelPreparationState.notInstalled, .warmingUp, .failed, .ready], id: \.rawValue) { state in
                LocalModelStartup(state: state, setup: {}, retry: {}) {
                    Label("Ready · Hold \(PushToTalkShortcut.defaultShortcut.display) to talk", systemImage: "mic")
                        .accessibilityLabel("Ready. Hold \(PushToTalkShortcut.defaultShortcut.spoken) to talk")
                }
            }
        }.padding()
    }
}
#endif
