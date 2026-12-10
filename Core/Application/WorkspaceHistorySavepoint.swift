import Foundation

/// Captured together with a save request, so completing an older write cannot mark later edits saved.
struct WorkspaceHistorySavepoint: Sendable {
    let generation: UInt64
    let contentStateID: UUID
    let entryID: UUID?
    private let document: ArtDocument
    private let externalRevision: UInt64

    init(generation: UInt64, contentStateID: UUID, entryID: UUID?, document: ArtDocument, externalRevision: UInt64) {
        self.generation = generation
        self.contentStateID = contentStateID
        self.entryID = entryID
        self.document = Self.normalized(document)
        self.externalRevision = externalRevision
    }

    func matches(generation: UInt64, contentStateID: UUID, document: ArtDocument, externalRevision: UInt64) -> Bool {
        self.generation == generation && self.contentStateID == contentStateID &&
            self.externalRevision == externalRevision && self.document == Self.normalized(document)
    }

    private static func normalized(_ input: ArtDocument) -> ArtDocument {
        var document = input
        document.metadata.name = ""
        document.metadata.updatedAt = .distantPast
        document.metadata.accumulatedPaintingTime = 0
        document.activeLayerID = document.layers.first?.id ?? document.activeLayerID
        return document
    }
}

struct HistoryPreviewOrigin {
    let stateID: UUID
    let wasDirty: Bool
    let selection: SelectionState
}
