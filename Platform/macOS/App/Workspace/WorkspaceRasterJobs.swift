import Foundation

/// A canvas has one pending region operation. No worker captures the editor.
/// Validation of the actual layer and selection stays with each caller.
@MainActor
final class WorkspaceRasterJobs {
    enum Kind { case selection, refinement, generator }

    private let onChange: () -> Void
    private var token: WorkCancellation?
    private(set) var pending: Task<Void, Never>?
    private(set) var revision: UInt64 = 0
    private(set) var kind: Kind? {
        willSet { if kind != newValue { onChange() } }
    }

    init(onChange: @escaping () -> Void = {}) {
        self.onChange = onChange
    }

    func cancel() {
        revision &+= 1
        token?.cancel()
        pending?.cancel()
        reset()
    }

    private func reset() {
        token = nil
        pending = nil
        kind = nil
    }

    func submit<Output: Sendable>(
        _ kind: Kind,
        work: @escaping @Sendable (WorkCancellation) -> Output,
        publish: @escaping @MainActor (Output) -> Void
    ) {
        cancel()
        let ticket = WorkCancellation()
        self.token = ticket
        self.kind = kind
        pending = Task { [weak self] in
            guard !ticket.isCancelled else { return }
            let result = await Task.detached(priority: .userInitiated) { work(ticket) }.value
            guard let self, self.token === ticket else { return }
            // Clear the old task before publication can start a new one.
            self.reset()
            guard !Task.isCancelled, !ticket.isCancelled else { return }
            publish(result)
        }
    }

    deinit {
        token?.cancel()
        pending?.cancel()
    }
}
