import Foundation
import JevCore
import Testing
@testable import JevMac

struct LocalModelStartupTests {
    @Test func allPreparationPhasesShareOneAnnouncement() {
        for phase in [LocalModelPreparationState.compilingModel, .loading, .warmingUp] {
            #expect(phase.startupTitle == "Preparing the local model")
            #expect(!phase.allowsLocalPushToTalk)
        }
    }

    @Test func onlyReadyAllowsLocalSpeech() {
        #expect(!LocalModelPreparationState.notInstalled.allowsLocalPushToTalk)
        #expect(!LocalModelPreparationState.failed.allowsLocalPushToTalk)
        #expect(LocalModelPreparationState.ready.allowsLocalPushToTalk)
        #expect(LocalModelPreparationState.failed.startupTitle != LocalModelPreparationState.notInstalled.startupTitle)
    }

    @Test func failuresUseOnlyKnownReasons() {
        let state = LocalModelPreparationState.failed
        #expect(state.startupDetail(error: CocoaError(.fileWriteOutOfSpace)).contains("disk space"))
        #expect(state.startupDetail(error: POSIXError(.ENOSPC)).contains("disk space"))
        #expect(state.startupDetail(error: POSIXError(.ENOMEM)).contains("free memory"))
        let unknown = NSError(domain: "private", code: 1, userInfo: [NSLocalizedDescriptionKey: "private path"])
        #expect(state.startupDetail(error: unknown) == state.startupDetail())
        #expect(state.startupDetail().contains("hosted model in Settings"))
    }

    @Test func setupDisclosesDownloadAndBothInputRoutes() {
        let setup = LocalModelPreparationState.notInstalled.startupDetail()
        #expect(setup.contains("once") && setup.contains("1.4 GB") && setup.contains("free"))
        let help = LocalModelPreparationState.warmingUp.startupDetail()
        #expect(help.contains("type a command") && help.contains("⌃Space"))
    }
}
