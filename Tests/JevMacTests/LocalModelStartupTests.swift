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
}
