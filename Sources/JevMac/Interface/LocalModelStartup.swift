import JevCore
import SwiftUI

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
}

/// Wrap the local panel at startup only. The host owns setup, retries and microphone access.
/// Keep the draft outside this view and never replace Stop during an active task.
public struct LocalModelStartup<Content: View>: View {
    let state: LocalModelPreparationState
    let setup: () -> Void
    let retry: () -> Void
    let content: () -> Content
    @Environment(\.accessibilityReduceMotion) private var reduced

    public init(state: LocalModelPreparationState, setup: @escaping () -> Void,
                retry: @escaping () -> Void, @ViewBuilder content: @escaping () -> Content) {
        self.state = state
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
        .onChange(of: state.startupTitle, initial: true) { old, new in
            if old != new || !state.allowsLocalPushToTalk {
                AccessibilityNotification.Announcement(new).post()
            }
        }
    }

    private var detail: String {
        switch state {
        case .notInstalled: "Set up the model to use push-to-talk on this Mac."
        case .failed: "Try loading the model again to use push-to-talk."
        case .compilingModel, .loading, .warmingUp:
            "First setup can take a few minutes. You can hold Control Space to talk once the model is ready."
        case .ready: ""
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
                    Label("Ready · Hold Control Space to talk", systemImage: "mic")
                }
            }
        }.padding()
    }
}
#endif
