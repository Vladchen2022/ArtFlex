import AppKit

/// non-Sendable 타입을 DispatchQueue 클로저에서 캡처하기 위한 래퍼
final class WorkspaceUncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
