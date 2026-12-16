import ApplicationServices
import Testing
@testable import SaysoCore

@Suite struct ControlAXMessagingTests {
    @Test func setupFailureSendsNoWrite() {
        var writes = 0
        #expect(throws: ControlAXMessaging.WriteError.timeoutSetupFailed) {
            try ControlAXMessaging.write(settingTimeout: false, rejection: "Rejected") {
                writes += 1
                return .cannotComplete
            }
        }
        #expect(writes == 0)
    }

    @Test func acceptedSelectionWithoutReadbackIsUnconfirmed() {
        var writes = 0
        var readbacks = 0
        #expect(throws: ControlAXMessaging.WriteError.unconfirmed) {
            try ControlAXMessaging.write(
                settingTimeout: true, rejection: "Visible row rejected selection",
                verify: {
                    readbacks += 1
                    return false
                }
            ) {
                writes += 1
                return .success
            }
        }
        #expect(writes == 1)
        #expect(readbacks == 1)
    }

    @Test func unsupportedWriteRetainsRejection() {
        #expect(throws: SaysoError.invalidAction("Rejected")) {
            try ControlAXMessaging.write(settingTimeout: true, rejection: "Rejected") {
                .actionUnsupported
            }
        }
    }
}
