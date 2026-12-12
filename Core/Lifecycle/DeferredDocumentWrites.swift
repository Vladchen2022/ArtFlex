/// Only a plain save can be queued. A rejected Save As or close confirmation
/// must never erase an earlier accepted request. A new document starts empty.
public struct DeferredDocumentWrites: Sendable {
    public enum Blocker: Sendable { case recording, recovery }
    private var saveAfter: Blocker?
    private var recoveryAfterRecording = false

    public init() {}

    public static func blocker(recording: Bool, recovering: Bool) -> Blocker? {
        if recording { return .recording }
        return recovering ? .recovery : nil
    }

    public var isWaitingForRecording: Bool { saveAfter == .recording || recoveryAfterRecording }

    @discardableResult
    public mutating func requestSave(after blocker: Blocker, mayDefer: Bool) -> Bool {
        guard mayDefer else { return false }
        saveAfter = blocker
        return true
    }

    public mutating func deferRecovery() { recoveryAfterRecording = true }
    public mutating func cancelRecovery() { recoveryAfterRecording = false }

    public mutating func resume(after blocker: Blocker) -> (save: Bool, recovery: Bool) {
        let save = saveAfter == blocker
        let recovery = blocker == .recording && recoveryAfterRecording
        if save { saveAfter = nil }
        if recovery { recoveryAfterRecording = false }
        return (save, recovery)
    }
}
