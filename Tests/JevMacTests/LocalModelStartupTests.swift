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

    @Test func quickLaunchCancelsPreparationAndSkipsReady() async {
        let pending = Task { await LocalModelPreparationState.loading.startupAnnouncement(afterNotice: false) }
        pending.cancel()
        #expect(await pending.value == nil)
        #expect(await LocalModelPreparationState.ready.startupAnnouncement(afterNotice: false) == nil)
    }

    @Test func slowLaunchAndFailureAreAnnounced() async {
        let warmup = LocalModelPreparationState.warmingUp
        #expect(await warmup.startupAnnouncement(afterNotice: false) == warmup.startupTitle)
        for phase in [LocalModelPreparationState.ready, .failed, .notInstalled] {
            #expect(await phase.startupAnnouncement(afterNotice: true) == phase.startupTitle)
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

    @Test func setupAndDiskFailureUseTheSelectedModel() {
        for (model, size) in [(Decision2Model.eos, "1.4 GB"), (.kai, "1.1 GB")] {
            let setup = LocalModelPreparationState.notInstalled.startupDetail(model: model)
            let disk = LocalModelPreparationState.failed.startupDetail(model: model, error: POSIXError(.ENOSPC))
            #expect(setup.contains(size))
            #expect(disk.contains(size))
            #expect(disk.contains("extra space"))
        }
    }

    @Test func setupDisclosesDownloadAndBothInputRoutes() {
        let setup = LocalModelPreparationState.notInstalled.startupDetail()
        #expect(setup.contains("once") && setup.contains("1.4 GB") && setup.contains("free"))
        let help = LocalModelPreparationState.warmingUp.startupDetail()
        #expect(help.contains("type a command") && help.contains(PushToTalkShortcut.defaultShortcut.display))
        if let custom = PushToTalkShortcut.parse("opt+shift+space") {
            let customHelp = LocalModelPreparationState.warmingUp.startupDetail(shortcut: custom)
            #expect(customHelp.contains(custom.display))
        }
    }
}
