import ArtFlexLifecycle
import Testing

struct DeferredDocumentWritesTests {
    @Test func rejectedSecondRequestCannotLoseAcceptedSave() {
        for blocker in [DeferredDocumentWrites.Blocker.recovery, .recording] {
            var queue = DeferredDocumentWrites()
            let accepted = queue.requestSave(after: blocker, mayDefer: true)
            let refused = queue.requestSave(after: blocker, mayDefer: false)
            #expect(accepted && !refused)
            let first = queue.resume(after: blocker)
            let second = queue.resume(after: blocker)
            #expect(first.save && !second.save)
        }
    }

    @Test func simultaneousRecoveryIsNotLostWhenManualSaveCannotFinish() {
        var queue = DeferredDocumentWrites()
        queue.deferRecovery()
        queue.requestSave(after: .recording, mayDefer: true)
        let unrelated = queue.resume(after: .recovery)
        #expect(!unrelated.save && !unrelated.recovery)
        #expect(queue.isWaitingForRecording)
        let ready = queue.resume(after: .recording)
        #expect(ready.save && ready.recovery)
        #expect(!queue.isWaitingForRecording)
    }

    @Test func requestsArePerDocumentAndDuplicateSavesCoalesce() {
        var first = DeferredDocumentWrites()
        var second = DeferredDocumentWrites()
        first.requestSave(after: .recovery, mayDefer: true)
        first.requestSave(after: .recovery, mayDefer: true)
        first.deferRecovery()
        first.cancelRecovery()
        let other = second.resume(after: .recovery)
        let once = first.resume(after: .recovery)
        let again = first.resume(after: .recovery)
        #expect(!other.save && once.save && !again.save)
        #expect(!first.isWaitingForRecording)
    }
}
