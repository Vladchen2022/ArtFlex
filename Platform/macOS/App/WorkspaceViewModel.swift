import ArtFlexPolicies
import ArtFlexLifecycle
import AppKit
import Combine
import SwiftUI
import os
@preconcurrency import Metal

enum BrightnessAdjustmentEditorMode: Equatable {
    case colorParameters
    case curves
}

struct PreparedAdjustmentLayerContext {
    let layerID: LayerID
    let sourceTexture: MTLTexture
}

enum ProjectSaveIndicatorState: Equatable {
    case unsaved
    case saved
    case notYetSaved
    case saving
}

@MainActor
final class QuickColorPickerPresentationProxy: ObservableObject {
    @Published fileprivate(set) var state: QuickColorPickerState?
}

@MainActor
final class WorkspaceViewModel: ObservableObject, BrushParameterEditing {
    var brushToolSession: ToolSessionState { workspace.toolSession }

    func editBrushParameters(resetPreview: Bool, _ change: (inout ToolSessionState) -> Void) {
        bootstrap.workspaceStore.updateToolSession(change)
        if resetPreview { StageOneBrushPreviewRasterizer.resetCache() }
        refreshToolSessionOnly()
    }

    var createDocumentInNewSession: ((String, CanvasSize, Int, ArtPixelFormat, ArtColorSpace, SimplePaintingProfile?) -> Void)?
    @Published var simplePaintingProfile: SimplePaintingProfile?
    @Published var simpleBrushPresetID: String?
    var simplePaintingBrushes: [BrushPreset] = []
    @Published var simpleHistoryExitRequest: VisibleHistoryNavigationDirection?
    var newCanvasSimpleProfile: SimplePaintingProfile?
    struct RegularPaintingPresentation {
        let session: ToolSessionState
        let groups: [String: ToolKind]
        let canvasLocked: Bool
        let luminosityPreview: Bool
        let proofProfile: ManagedRGBProfile?
    }
    var regularPaintingTools: RegularPaintingPresentation?
    var simplePaintingToolsByProfile: [UUID: (session: ToolSessionState, brushID: String?)] = [:]
    var openDocumentInNewSession: ((URL) -> Void)?
    var recoverDocumentInNewSession: ((URL) -> Void)?
    var isSessionActive = true {
        didSet { if !isSessionActive { momentaryTools.focusLost() } }
    }
    private(set) lazy var momentaryTools = WorkspaceMomentaryTools(owner: self)
    let canvasLayerPicker = CanvasLayerPicker()
    weak var commandHost: WorkspaceViewModel?
    private(set) lazy var editingSessions: WorkspaceEditingSessions = {
        let sessions = WorkspaceEditingSessions()
        sessions.onStateChange = { [weak self] in self?.objectWillChange.send() }
        return sessions
    }()
    var hasModalEditSession: Bool { editingSessions.hasModalDraft }

    @Published var showsDualCanvas = false
    @Published var colorProofProfile: ManagedRGBProfile?
    @Published var isColorManagementPresented = false
    nonisolated(unsafe) private var zoomKeyboardMonitor: Any?

    private(set) lazy var branches = WorkspaceBranchController(owner: self, bootstrap: bootstrap)
    private(set) lazy var layerExchange = WorkspaceLayerExchangeController(owner: self, bootstrap: bootstrap)
    var importExchangeInNewSession: ((OpenProjectResult, URL) -> Void)?
    var documentPreparation: DocumentPreparationCoordinator { editingSessions.preparation }
    @Published var retainsEditableFillParameters = false
    @Published var paintingBlocker: PaintingBlocker?
    @Published var preferredSelectionCombineMode: SelectionCombineMode = .replace
    @Published var isCommandSearchPresented = false
    @Published var historyPreviewImages: [UUID: CGImage] = [:]
    var selectionPreviewCoordinator: LatestPreviewCoordinator<SelectionShape?> { editingSessions.selectionPreview }
    var textureAdjustmentCoordinator: LatestPreviewCoordinator<WorkspaceUncheckedBox<MTLTexture>> { editingSessions.texturePreview }
    private(set) lazy var textureAdjustmentRenderer = TextureAdjustmentRenderer(metal: bootstrap.metalContext, serializer: bootstrap.textureSerializer)
    private var filePanelObservation: AnyCancellable?
    var historyPreviewImageTask: Task<Void, Never>?

    var canvasCapacityPolicy: CanvasCapacityPolicy {
        bootstrap.canvasCapacityPolicy
    }

    struct TipImageLibraryReferenceSummary: Equatable {
        var currentBrushUsesPrimary = false
        var currentBrushUsesCompoundSecondary = false
        var smudgeBrushUsesPrimary = false
        var currentTextureFillUsesImportedTip = false
        var presetPrimaryNames: [String] = []
        var presetCompoundSecondaryNames: [String] = []

        var currentBrushPrimaryCount: Int {
            currentBrushUsesPrimary ? 1 : 0
        }

        var smudgeBrushPrimaryCount: Int {
            smudgeBrushUsesPrimary ? 1 : 0
        }

        var presetPrimaryCount: Int {
            presetPrimaryNames.count
        }

        var currentBrushCount: Int {
            currentBrushPrimaryCount + (currentBrushUsesCompoundSecondary ? 1 : 0)
        }

        var smudgeBrushCount: Int {
            smudgeBrushPrimaryCount
        }

        var currentTextureFillCount: Int {
            currentTextureFillUsesImportedTip ? 1 : 0
        }

        var presetCount: Int {
            presetPrimaryCount + presetCompoundSecondaryNames.count
        }

        var totalCount: Int {
            currentBrushCount + smudgeBrushCount + currentTextureFillCount + presetCount
        }

        var isReferenced: Bool {
            totalCount > 0
        }
    }

    static let runSamePathCommitTest = false
    private static let runSamplingTruthTest = false
    static let maxSavedSnapshotCount = 6
    static let savedSnapshotThumbnailDimension = 92
    static let snapshotComparePreviewDimension = 960
    private static let maxReferenceImageSlotCount = 5
    static let luminosityReferenceAutoRefreshDelay: Duration = .seconds(2)
    static let luminosityReferenceVisibleResumeDelay: Duration = .milliseconds(150)
    static let navigatorPreviewMinimumRefreshIntervalNanoseconds: UInt64 = 250_000_000
    static let navigatorPreviewCoalescingDelayNanoseconds: UInt64 = 100_000_000

    static func navigatorPreviewRefreshDelayNanoseconds(
        now: UInt64,
        lastRefresh: UInt64?
    ) -> UInt64 {
        guard let lastRefresh, now >= lastRefresh else {
            return navigatorPreviewCoalescingDelayNanoseconds
        }
        let elapsed = now - lastRefresh
        let rateLimitDelay = elapsed >= navigatorPreviewMinimumRefreshIntervalNanoseconds
            ? 0
            : navigatorPreviewMinimumRefreshIntervalNanoseconds - elapsed
        return max(rateLimitDelay, navigatorPreviewCoalescingDelayNanoseconds)
    }

    static func makeDefaultReferenceImageSlots() -> [ReferenceImageSlotState] {
        (0..<maxReferenceImageSlotCount).map { ReferenceImageSlotState(id: $0) }
    }

    static func normalizedAvailableTool(_ tool: ToolKind) -> ToolKind {
        tool
    }

    @Published private(set) var workspace: WorkspaceState {
        didSet { editingSessions.reconcileMaskTarget(with: workspace.document) }
    }
    @Published private(set) var sceneSnapshot: CanvasSceneSnapshot
    @Published private(set) var status: WorkspaceStatus?
    @Published var isPanModeActive = false
    @Published var isCanvasViewportLocked = false
    @Published var showsTransparencyCheckerboard = true
    @Published var isPixelGridEnabled = true
    @Published var canUndo = false
    @Published var canRedo = false
    var visibleHistoryPreviewTargetCount: Int? { historyNavigator.visibleHistoryPreviewTargetCount }
    // Content edits and autosave scheduling are separate clocks. Rescheduling a
    // backup (for example on app deactivation) must not invalidate a completed save.
    var hasUnsavedChanges: Bool {
        get { documentSession.hasUnsavedChanges }
        set {
            if newValue, (isHistoryNavigating || historyNavigator.isPreviewing), !historyNavigator.isApplyingHistoryState { historyNavigator.abandonHistoryPreviewForEditing() }
            documentSession.setDirty(newValue)
        }
    }
    var isHistoryNavigating: Bool { historyNavigator.isHistoryNavigating }
    private(set) lazy var historyNavigator = WorkspaceHistoryNavigator(
        history: bootstrap.historyController, session: documentSession, editor: self,
        onChange: { [weak self] in self?.objectWillChange.send() }
    )
    var hasRecoveryProject: Bool { documentSession.hasRecoveryProject }
    var isProjectSaving: Bool { documentSession.isProjectSaving }
    @Published var isNewCanvasSheetPresented = false
    private(set) lazy var composites = WorkspaceComposites(
        workspaceStore: bootstrap.workspaceStore,
        strokeEngine: bootstrap.strokeEngine,
        layerSurfaceStore: bootstrap.layerSurfaceStore,
        canvasCompositeRenderer: bootstrap.canvasCompositeRenderer,
        textureSerializer: bootstrap.textureSerializer
    )
    private(set) lazy var rasterExport = WorkspaceRasterExport(
        workspaceStore: bootstrap.workspaceStore,
        textureSerializer: bootstrap.textureSerializer,
        filePanelService: bootstrap.filePanelService,
        commandQueue: bootstrap.metalContext.commandQueue,
        composites: composites,
        rasterExporter: bootstrap.rasterExporter,
        layerContentBoundsDetector: bootstrap.layerContentBoundsDetector,
        generation: { [weak self] in self?.documentRenderGeneration ?? .max },
        revision: { [weak self] in self?.documentChangeRevision ?? .max },
        presentationChanged: { [weak self] in self?.objectWillChange.send() },
        showStatus: { [weak self] status in self?.showStatus(status) }
    )
    var isRasterExportSheetPresented: Bool {
        get { rasterExport.isRasterExportSheetPresented }
        set { if !newValue { rasterExport.dismissRasterExportSheet() } }
    }
    var isRasterExporting: Bool { rasterExport.isRasterExporting }
    private(set) lazy var patternImport = WorkspacePatternImport(
        workspaceStore: bootstrap.workspaceStore,
        filePanelService: bootstrap.filePanelService,
        patternLibraryPersistenceController: bootstrap.patternLibraryPersistenceController,
        generation: { [weak self] in self?.documentRenderGeneration ?? .max },
        presentationChanged: { [weak self] in self?.objectWillChange.send() },
        libraryUpdated: { [weak self] changed in
            if changed { self?.persistPatternLibrary() }
            self?.refreshLightweight()
        },
        showStatus: { [weak self] status in self?.showStatus(status) }
    )
    @Published var brushLibraryRevealRequestID: UInt64 = 0
    @Published private(set) var canMergeDown = false
    @Published private(set) var canMergeVisible = false
    @Published var strokeResetToken = 0
    /// Advances only when the entire document and its GPU surface graph are replaced.
    /// Canvas hosts use this identity to discard coordinators that still retain the
    /// previous document's surface IDs or drawable state.
    var documentRenderGeneration: UInt64 { documentSession.version.generation }
    @Published var isGeneratorRegionSelectionArmed = false
    @Published var isGeneratorStrokeModeEnabled = false
    var linearGradientState: LinearGradientInteractionState {
        get { gradientSession.linear }
        set { gradientSession.linear = newValue }
    }
    var sectorGradientState: SectorGradientInteractionState {
        get { gradientSession.sector }
        set { gradientSession.sector = newValue }
    }
    @Published var gradientSettings = GradientSettings.currentColorToTransparent(.black)
    @Published var gradientFollowsSelectedColor = true
    @Published var toolGroupSurfaceTools = ToolSidebarGroup.defaultSurfaceTools
    @Published var freeTransformToolMode = FreeTransformToolMode.standard
    @Published var preciseTransformLocksAspectRatio = true
    @Published var selectedPerspectiveAnchorID: UUID?
    @Published var blockReferenceEditorState = BlockReferenceEditorState()
    @Published var blockReferenceWorkflow = BlockReferenceWorkflowState()
    @Published var perspectiveGuideMatchState = PerspectiveGuideMatchState()
    @Published var isBlockReferenceCameraNavigating = false
    var blockReferenceCameraPreview: BlockReferenceCamera?
    let blockReferenceCameraRenderState = BlockReferenceCameraRenderState()
    var isApplyingGradientCommit: Bool { gradientSession.isCommitting }
    @Published var fillSettings = FillSettings.stageOneDefault
    @Published var smartSelectionSettings = SmartSelectionSettings.stageOneDefault
    @Published var smartSelectionDisplayMode: SmartSelectionDisplayMode = .tint
    private(set) lazy var rasterJobs = WorkspaceRasterJobs { [weak self] in self?.objectWillChange.send() }
    var isRefiningSelection: Bool { rasterJobs.kind == .refinement }
    @Published var isSavingSnapshot = false
    @Published var isPreparingSnapshotCompare = false
    var isProjectOpening: Bool { documentSession.isProjectOpening }
    @Published var isLuminosityPreviewEnabled = false
    @Published var isBrushTipCanvasFocused = false
    @Published var isBrushTipEditorVisible = false
    @Published var brushTipEditorBrushSize: Float = 28
    @Published var isColorBlocksPanelFocused = false
    @Published var brushTipDraft = BrushTipDraft()
    var brushTipDraftMaskData: Data? { brushTipDraft.pending?.maskData }
    var hasPendingBrushTipDraft: Bool { brushTipDraft.pending != nil }
    var canUndoBrushTipDraft: Bool { brushTipDraft.canUndo }
    var canRedoBrushTipDraft: Bool { brushTipDraft.canRedo }
    var lassoSamplingDebugPoints: [CanvasPoint] = []
    var samePathCommittedDebugShape: SelectionShape?
    var samePathPreviewDebugShape: SelectionShape?

    let bootstrap: AppBootstrap
    var sharedDocumentFiles: DocumentFileRegistry { bootstrap.documentFiles }
    var sharedLibraryServices: AppLibraryServices { bootstrap.libraryServices }
    var ideationBranchActivityHandler: (() -> Void)?
    var ideationOperationHandler: ((IdeationCanvasOperation) -> Void)?
    var ideationUndoHandler: (() -> Bool)?
    var ideationRedoHandler: (() -> Bool)?
    var canvasContentChangeHandler: (() -> Void)?
    var isApplyingMirroredIdeationOperation = false
    private var statusDismissTask: Task<Void, Never>?
    let maskThumbnailStore = MaskThumbnailStore()
    var layerOpacityEdit: (layerID: LayerID, didMutate: Bool)?
    var perspectiveGuideInteractionTarget: PerspectiveGuideInteractionTarget?
    var perspectiveGuideInteractionLastPoint: CanvasPoint?
    var perspectiveGuideInteractionHasCheckpoint = false
    var isAdjustingPerspectiveGuideStyle = false
    var blockReferenceInteractionStartPoint: CanvasPoint?
    var blockReferenceInteractionStartWorldPoint: BlockVector3?
    var blockReferenceMoveStartPosition: BlockVector3?
    var blockReferenceMoveStartPositions: [UUID: BlockVector3] = [:]
    var blockReferenceMoveStartModuleBasePoints: [UUID: BlockVector3] = [:]
    var blockReferenceMoveStartCustomPivot: BlockVector3?
    var blockReferenceInteractionHasCheckpoint = false
    var blockReferenceGizmoDragSession: BlockReferenceGizmoDragSession?
    var blockReferenceHumanJointDragSession: BlockHumanJointDragSession?
    var isAdjustingBlockReferenceParameters = false
    var blockReferenceCameraNavigationMode: BlockReferenceNavigationMode?
    var blockReferenceCameraNavigationStart: BlockReferenceCamera?
    var blockReferenceCameraZoomCommitTask: Task<Void, Never>?
    var generatorStrokeSession = GeneratorStrokeSession()
    var textureFillSeedSequence: UInt64 = 0
    var isChoosingPaletteImage = false
    var imagePaletteExtractor: ImagePaletteExtractor { bootstrap.imagePaletteExtractor }
    var snapshotSaveRequestID: UInt64 = 0
    var snapshotSaveTask: Task<Void, Never>?
    var snapshotComparePreparationRequestID: UInt64 = 0
    var snapshotComparePreparationTask: Task<Void, Never>?
    var adjustmentLayerCheckpointResetTask: Task<Void, Never>?
    var adjustmentLayerCheckpointLayerID: LayerID?
    var lastLassoOverlayRefreshUptime: TimeInterval = 0
    @Published var canvasContentRevision: UInt64 = 0
    @Published private(set) var selectionRevision: UInt64 = 0
    @Published private(set) var viewportRevision: UInt64 = 0
    @Published var canvasViewportMetricsRevision: UInt64 = 0
    private(set) lazy var thumbnails = WorkspaceLayerThumbnails(
        surfaces: bootstrap.layerSurfaceStore, queue: bootstrap.metalContext.commandQueue,
        serializer: bootstrap.textureSerializer, composites: composites
    )
    var layerThumbnailRevision: UInt64 { thumbnails.revision }
    @Published var transformPreviewRevision: UInt64 = 0
    @Published var savedSnapshots: [CanvasSavedSnapshot] = [] {
        didSet {
            if oldValue.map(\.id) != savedSnapshots.map(\.id) { documentSession.noteExternalChange() }
        }
    }
    @Published var ideationSession: IdeationSessionState?
    @Published var snapshotCompareSession: SnapshotCompareSessionState?
    let quickColorPickerPresentation = QuickColorPickerPresentationProxy()
    var quickColorPickerState: QuickColorPickerState? {
        didSet {
            quickColorPickerPresentation.state = quickColorPickerState
        }
    }
    @Published var recentBrushAdjustmentRedrawRevision: UInt64 = 0
    @Published var isWorkspaceChromeHidden = false
    @Published var colorAdjustmentOverlayState = ColorAdjustmentOverlayState.inactive
    @Published var curveAdjustmentOverlayState = CurveAdjustmentOverlayState.inactive
    @Published var colorAdjustmentRedrawRevision: UInt64 = 0
    @Published var referenceImageSlots = WorkspaceViewModel.makeDefaultReferenceImageSlots()
    @Published var selectedReferenceImageSlotID: Int?
    @Published var referenceImagePreviewColor: RGBAColor?
    @Published var referenceImagePreviousPickedColor: RGBAColor?
    @Published var referenceImageLoadingSlotIDs: Set<Int> = []
    @Published var isReferenceImageFloatingPanelPresented = false
    var currentProjectURL: URL? { documentSession.currentProjectURL }

    var projectSaveIndicatorState: ProjectSaveIndicatorState {
        if isProjectSaving {
            return .saving
        }
        if hasUnsavedChanges {
            return .unsaved
        }
        return currentProjectURL == nil ? .notYetSaved : .saved
    }
    var lastSyncedTimelapseDocumentContext: TimelapseDocumentContext?
    var shouldResumeTimelapseAfterIdeation = false
    var shouldResumeTimelapseAfterSnapshotCompare = false
    var isChoosingTimelapseDirectory = false
    var snapshotPreviewPreparationTasks: [UUID: Task<Void, Never>] = [:]
    var frozenSnapshotPreviewPreparationTask: Task<Void, Never>?
    let patternPlacementTextureCache: NSCache<NSUUID, PatternPlacementTextureCacheEntry> = {
        let cache = NSCache<NSUUID, PatternPlacementTextureCacheEntry>()
        cache.countLimit = 8
        cache.totalCostLimit = 256 * 1024 * 1024
        cache.name = "ArtFlex.PatternPlacementTextures"
        return cache
    }()
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    var referenceImageUpgradeTasks: [Int: Task<Void, Never>] = [:]
    private(set) lazy var documentSession = WorkspaceDocumentSession(
        editor: self, persistence: bootstrap.persistenceController, store: bootstrap.workspaceStore,
        history: bootstrap.historyController, registry: bootstrap.documentFiles, panels: bootstrap.filePanelService,
        onChange: { [weak self] in self?.objectWillChange.send() }
    )
    var gradientSession: GradientSessionController { editingSessions.gradient }
    var deferredGradientAction: DeferredGradientAction? {
        get { gradientSession.deferredAction }
        set { gradientSession.deferredAction = newValue }
    }
    let selectionTraceLogger = Logger(subsystem: "ArtFlex", category: "SelectionTrace")
    let brushStrokeLogger = Logger(subsystem: "ArtFlex", category: "BrushStroke")
    let transformLogger = Logger(subsystem: "ArtFlex", category: "Transform")
    var latestCanvasViewportSize: CGSize = .zero
    var lastCanvasHoverPoint: CanvasPoint?
    weak var canvasZoomPointerView: NSView?
    var isQuickColorPickerShortcutActive = false
    var quickColorPickerDraftState: QuickColorPickerState?
    var previousToolBeforeEyedropper: ToolKind?
    var recentBrushAdjustmentSelectedCount = 0
    var recentBrushAdjustmentOpacity: Float = 1
    var recentBrushAdjustmentBrightness: Float = 0
    var recentBrushAdjustmentSaturation: Float = 0
    var isRecentBrushSelectionHighlightActive = false
    var lastRecentBrushAdjustmentSyncState: RecentBrushAdjustmentSyncState?
    var documentChangeRevision: UInt64 = 0
    var strokePacketCount = 0
    var activePaintVariationSeed: UInt32 = 0
    var brightnessAdjustmentEditorMode: BrightnessAdjustmentEditorMode = .colorParameters
    var colorAdjustmentBrushMode: ColorAdjustmentBrushMode = .paint
    var colorAdjustmentStrokePacketCount = 0
    var colorAdjustmentPreviewRenderInFlight: Bool {
        get { editingSessions.colorAdjustmentPreviewRenderInFlight }
        set { editingSessions.colorAdjustmentPreviewRenderInFlight = newValue }
    }
    var colorAdjustmentPreviewRenderNeedsResubmit: Bool {
        get { editingSessions.colorAdjustmentPreviewRenderNeedsResubmit }
        set { editingSessions.colorAdjustmentPreviewRenderNeedsResubmit = newValue }
    }
    var colorAdjustmentPreviewToken: UInt64 {
        get { editingSessions.colorAdjustmentPreviewToken }
        set { editingSessions.colorAdjustmentPreviewToken = newValue }
    }
    var colorAdjustmentAllowsIdleModeHotkeys = false
    var curveAdjustmentBrushMode: CurveAdjustmentBrushMode = .paint
    var curveAdjustmentStrokePacketCount = 0
    var curveAdjustmentPreviewRenderInFlight: Bool {
        get { editingSessions.curveAdjustmentPreviewRenderInFlight }
        set { editingSessions.curveAdjustmentPreviewRenderInFlight = newValue }
    }
    var curveAdjustmentPreviewRenderNeedsResubmit: Bool {
        get { editingSessions.curveAdjustmentPreviewRenderNeedsResubmit }
        set { editingSessions.curveAdjustmentPreviewRenderNeedsResubmit = newValue }
    }
    var curveAdjustmentPreviewToken: UInt64 {
        get { editingSessions.curveAdjustmentPreviewToken }
        set { editingSessions.curveAdjustmentPreviewToken = newValue }
    }
    var curveAdjustmentAllowsIdleModeHotkeys = false
#if DEBUG
    var debugColorAdjustmentResolutionDecisionOverride: ColorAdjustmentResolutionDecision?
    var debugCurveAdjustmentResolutionDecisionOverride: CurveAdjustmentResolutionDecision?
    var debugPixelOperationHistoryCaptureModeOverride: HistoryCaptureMode?
    var debugFillAtPointHistoryCaptureModeOverride: HistoryCaptureMode?
    var debugPreventsPixelEditPreparation = false
    var debugUsesDenseSelectionStaging = false
    var debugRejectsPixelEditCompletion = false
    var debugRejectsGradientCompletion = false
    var debugGradientCompletionCount = 0
    var debugTimelapseDocumentContextSyncCount = 0

    func debugSetCommittedSelectionShapeForTests(_ shape: SelectionShape?) {
        bootstrap.workspaceStore.updateSelection { selection in
            selection.committedShape = shape
            selection.inProgressShape = nil
            selection.anchorPoint = nil
            selection.activeKind = nil
            selection.activeCombineMode = .replace
        }
        refresh(reason: "debugSetCommittedSelectionShapeForTests")
    }

    func debugPerformRecoveryAutosaveNowForTests() { documentSession.testRecovery.schedule.fireNowForTesting() }
    func debugExpireRecoveryAutosaveDeadlineForTests() { documentSession.testRecovery.schedule.expireDeadlineForTesting() }
    var debugRecoveryAutosaveBeforeInstall: (() -> Void)? {
        get { documentSession.testRecovery.beforeInstall }
        set { documentSession.testRecovery.beforeInstall = newValue }
    }
    var debugRecoveryAutosaveWriteInFlight: Bool { documentSession.isWritingRecovery }
    var debugRecoveryAutosaveIsScheduled: Bool { documentSession.testRecovery.schedule.isScheduled }
#endif

    static let textureFillMinimumSliceDistance: Double = 2.5
    var freeTransformMoveLogCount = 0
    let interactionBounds = LayerInteractionBoundsCache()
    var lastLoggedWholeLayerOverlayUsesInteractionBounds: Bool?
    private(set) lazy var transformPreviewSessionBuilder = TransformPreviewSessionBuilder(device: bootstrap.metalContext.device)
    private(set) lazy var transformGPUCompositorResult: Result<TransformGPUCompositor, Error> = Result {
        try TransformGPUCompositor(device: bootstrap.metalContext.device)
    }
    private(set) lazy var referenceImageFloatingPanelController = ReferenceImageFloatingPanelController()
    @Published var isCanvasLuminosityReferenceActive = false
    let shortcutSettings = AppShortcutSettingsStore()
    var projectAccess: ProjectAccessController { documentSession.projectAccess }
    var luminosityReferenceSlotID: Int?
    var luminosityCaptureTask: Task<Void, Never>?
    var luminosityReferenceSourceRevision: UInt64 = 0
    var lastLuminosityCaptureRevision: UInt64 = 0
    var isReferenceImageInspectorVisible = false
    var luminosityReferenceHasPendingRefresh = false
    var navigatorPreviewRefreshTask: Task<Void, Never>?
    var isNavigatorPreviewVisible = false
    var navigatorPreviewHasPendingRefresh = false
    var navigatorPreviewRequestRevision: UInt64 = 0
    var lastNavigatorPreviewRefreshUptimeNanoseconds: UInt64?
    private(set) lazy var luminosityPresenter: StageOneCanvasPresenter? = {
        try? StageOneCanvasPresenter(device: bootstrap.metalContext.device)
    }()
    private(set) lazy var luminosityPostProcessor: LABLuminosityPostProcessor? = {
        try? LABLuminosityPostProcessor(device: bootstrap.metalContext.device)
    }()
    init(
        bootstrap: AppBootstrap,
        installsZoomKeyboardMonitor: Bool = true,
        preparesInitialTextures: Bool = true
    ) {
        self.bootstrap = bootstrap
        resetSelectionTraceLog()
        let libraries = bootstrap.libraryServices.store
        var didSanitizePersistedBrushResources = false
        var didSanitizePersistedPatternLibrary = false
        if !libraries.hasLoadedPersistence {
            didSanitizePersistedBrushResources = Self.restorePersistedBrushLibraryIfAvailable(in: bootstrap)
            didSanitizePersistedPatternLibrary = Self.restorePersistedPatternLibraryIfAvailable(in: bootstrap)
            Self.restorePersistedTextureFillLibraryIfAvailable(in: bootstrap)
            Self.restorePersistedBlockReferenceModuleLibraryIfAvailable(in: bootstrap)
            libraries.hasLoadedPersistence = true
        }
        Self.normalizeLegacySelectionIfNeeded(in: bootstrap.workspaceStore)
        Self.normalizeDisabledToolsIfNeeded(in: bootstrap.workspaceStore)
        let didApplyLaunchDefaultBrushPreset = Self.applyLaunchDefaultBrushPresetIfNeeded(in: bootstrap.workspaceStore)
        let state = bootstrap.workspaceStore.state
        if preparesInitialTextures {
            bootstrap.layerSurfaceStore.prepareTextures(
                for: state.document,
                metal: bootstrap.metalContext
            )
        }
        self.workspace = state
        self.gradientSettings = .currentColorToTransparent(state.toolSession.selectedColor)
        self.sceneSnapshot = WorkspaceViewModel.makeSceneSnapshot(
            workspace: state,
            bootstrap: bootstrap,
            canvasContentRevision: 0,
            selectionRevision: 0,
            viewportRevision: 0
        )
        filePanelObservation = bootstrap.filePanelService.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        if let group = ToolSidebarGroup.group(containing: state.toolSession.activeTool) {
            toolGroupSurfaceTools[group.id] = state.toolSession.activeTool
        }
        if preparesInitialTextures {
            seedDefaultBackgroundLayerIfNeeded(for: state.document)
        }
        bootstrap.timelapseRecorder.captureComposite = { [weak self] in
            guard let self else {
                throw CocoaError(.userCancelled)
            }
            return try self.composites.submitComposite(document: self.bootstrap.workspaceStore.state.document, includesLiveBrushContent: true)
        }
        bootstrap.timelapseRecorder.shouldDeferCapture = { [weak self] in
            guard let self else { return true }
            return self.isProjectSaving
                || self.isProjectOpening
                || self.documentSession.shouldDeferRecording
                || self.snapshotSaveTask != nil
                || self.isRasterExporting
                || self.bootstrap.strokeEngine.hasPendingBrushWork
        }
        bootstrap.timelapseRecorder.onBecameIdle = { [weak self] in
            self?.documentSession.recordingBecameIdle()
        }
        syncTimelapseDocumentContext()
        syncDrawingStatsDocumentContext()
        if installsZoomKeyboardMonitor {
            setupZoomKeyboardMonitor()
            setupMemoryPressureMonitor()
        }
        if didSanitizePersistedBrushResources || didApplyLaunchDefaultBrushPreset {
            persistBrushLibrary()
        }
        if didSanitizePersistedPatternLibrary {
            persistPatternLibrary()
        }
        if hasRecoveryProject {
            status = .init(kind: .info, message: "检测到自动恢复工程，可从顶部工具栏恢复")
        }
        let libraryLoadFailures = [
            bootstrap.brushLibraryPersistenceController.loadFailureDescription,
            bootstrap.patternLibraryPersistenceController.loadFailureDescription,
            bootstrap.textureFillLibraryPersistenceController.loadFailureDescription,
            bootstrap.blockReferenceModuleLibraryPersistenceController.loadFailureDescription
        ].compactMap { $0 }
        if !libraryLoadFailures.isEmpty {
            status = .init(kind: .error, message: libraryLoadFailures.joined(separator: "；"))
        }
        bootstrap.documentFiles.register(self)
        bootstrap.metalContext.resourceLedger.register(owner: self, reclaim: { [weak self] critical in
            self?.bootstrap.historyController.relieveMemoryPressure(critical: critical)
            self?.bootstrap.persistenceController.purgeSaveResourceCache()
        }) { [weak self] in self?.retainedCPUResourceBytes ?? 0 }
        bootstrap.metalContext.resourceLedger.register(owner: bootstrap.libraryServices) { [weak libraries = bootstrap.libraryServices] in
            libraries?.store.resources.retainedPayloadBytes ?? 0
        }
        refreshProcessResourceUsage()
        bootstrap.workspaceStore.onLibrariesChanged = { [weak self] in
            guard let self else { return }
            self.workspace = self.bootstrap.workspaceStore.state
        }
    }

    deinit {
        if let zoomKeyboardMonitor { NSEvent.removeMonitor(zoomKeyboardMonitor) }
        memoryPressureSource?.cancel()
    }

    private func setupMemoryPressureMonitor() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .main
        )
        source.setEventHandler { [weak self, weak source] in
            let events = source?.data ?? []
            Task { @MainActor [weak self] in
                self?.handleMemoryPressure(events)
            }
        }
        source.resume()
        memoryPressureSource = source
    }

    private func handleMemoryPressure(_ events: DispatchSource.MemoryPressureEvent) {
        let isCritical = events.contains(.critical)
        bootstrap.textureSerializer.trimStagingPool(
            toMaxResidentBytes: isCritical ? 0 : 8 * 1024 * 1024
        )
        patternPlacementTextureCache.removeAllObjects()
        StageOneBrushPreviewRasterizer.resetCache()
        bootstrap.strokeEngine.purgeTransientPreviewTexturesIfIdle()
        bootstrap.metalContext.resourceLedger.relieveMemoryPressure(critical: isCritical)
        bootstrap.persistenceController.purgeSaveResourceCache()
        bootstrap.canvasPresenter.purgeIdleCaches()
        rasterExport.clearPreview()
        Task { await maskThumbnailStore.clear() }

        cancelPendingSnapshotComparePreparation(resumeTimelapseIfNeeded: false)
        cancelSnapshotPreviewPreparationTasks()
        if snapshotCompareSession == nil {
            var trimmedSnapshots = savedSnapshots
            for index in trimmedSnapshots.indices {
                trimmedSnapshots[index].previewImage = nil
            }
            savedSnapshots = trimmedSnapshots
        }
        if isCritical {
            objectWillChange.send()
            thumbnails.clear()
            if hasUnsavedChanges {
                documentSession.scheduleRecoveryAutosave(delay: .seconds(10))
            }
            showStatus(.init(
                kind: .info,
                message: "系统内存紧张，已释放可重建缓存和较旧历史；画布内容未受影响"
            ))
        }
        canUndo = bootstrap.historyController.canUndo
        canRedo = bootstrap.historyController.canRedo
    }

    // Keep the direct path for responsive held-key zoom. Consuming a handled event
    // prevents a second zoom via the native menu key equivalent.
    private func setupZoomKeyboardMonitor() {
        zoomKeyboardMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isSessionActive else { return event }
            guard !MenuKeyboardOwnership.shared.isTracking else { return event }
            if NSApp.keyWindow?.identifier?.rawValue == "ReferenceImageFloatingPanel" {
                return event
            }
            if self.workspace.toolSession.activeTool == .blockReference,
               NSApp.keyWindow?.isMainWindow == true,
               NSApp.keyWindow?.attachedSheet == nil,
               !Self.isEditingTextInKeyWindow,
               self.handleBlockReferenceKeyDown(event) {
                return nil
            }
            guard NSApp.keyWindow?.isMainWindow == true, NSApp.keyWindow?.attachedSheet == nil,
                  !Self.isEditingTextInKeyWindow else { return event }
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            guard modifiers == .command || modifiers == [.command, .shift] else { return event }
            let id: String?
            switch event.charactersIgnoringModifiers {
            case "=", "+": id = "zoomIn"
            case "-": id = "zoomOut"
            case "0": id = "fit"
            case "1": id = "actualSize"
            default: id = nil
            }
            if let id { self.performCommand(id); return nil }
            return event
        }
    }

    static var isEditingTextInKeyWindow: Bool {
        guard let responder = NSApp?.keyWindow?.firstResponder else { return false }
        if let textView = responder as? NSTextView {
            return textView.isEditable
        }
        return responder is NSTextField
    }

    var eyedropperRequestID = UUID()
    var isEyedropperSampling = false

    // 增减选时保存的 base 选区，避免异步任务完成前状态被覆盖
    var pendingCombineBaseShape: SelectionShape?
    // 增减选时保存的 combineMode，避免 commitSelection 时 activeCombineMode 已被重置
    var pendingCombineMode: SelectionCombineMode?

    var selectionMoveBaseShape: SelectionShape?
    var selectionMoveAccumulatedDelta = CanvasPoint(x: 0, y: 0)
    var selectionMovePreviewOffset = CanvasPoint(x: 0, y: 0)

    func refresh(
        invalidatedLayerIDs: Set<LayerID>? = nil,
        reason: StaticString = "unspecified"
    ) {
        Self.normalizeDisabledToolsIfNeeded(in: bootstrap.workspaceStore)
        let state = bootstrap.workspaceStore.state
        let previousSceneSnapshot = sceneSnapshot
        if workspace.selection != state.selection {
            selectionRevision &+= 1
        }
        if workspace.viewport != state.viewport {
            viewportRevision &+= 1
        }
        guard bootstrap.layerSurfaceStore.prepareTextures(
            for: state.document,
            metal: bootstrap.metalContext
        ) else { showStatus(.init(kind: .error, message: bootstrap.layerSurfaceStore.lastResourceError ?? "图层资源不完整")); return }
        thumbnails.refresh(from: workspace.document, to: state.document, invalidated: invalidatedLayerIDs)
        workspace = state
        syncColorAdjustmentSessionToCurrentContextIfNeeded()
        syncCurveAdjustmentSessionToCurrentContextIfNeeded()
        let updatedSceneSnapshot = currentSceneSnapshot(for: state)
        sceneSnapshot = updatedSceneSnapshot
        scheduleNavigatorPreviewRefreshIfSourceChanged(
            previousSceneSnapshot: previousSceneSnapshot,
            currentSceneSnapshot: updatedSceneSnapshot
        )
        canUndo = bootstrap.historyController.canUndo
        canRedo = bootstrap.historyController.canRedo
        canMergeDown = state.document.activeMergeDownContext.map { !$0.destination.isAdjustmentLayer } ?? false
        canMergeVisible = state.document.mergeVisibleContext != nil
        syncSelectionOverlayProxy()
        scheduleWholeLayerInteractionBoundsRefreshIfNeeded(for: state)
        scheduleLuminosityCaptureIfSourceChanged(
            previousSceneSnapshot: previousSceneSnapshot,
            currentSceneSnapshot: updatedSceneSnapshot
        )
    }

    func refreshLightweight(reason: StaticString = "unspecified") {
        Self.normalizeDisabledToolsIfNeeded(in: bootstrap.workspaceStore)
        let state = bootstrap.workspaceStore.state
        let previousSceneSnapshot = sceneSnapshot
        if workspace.selection != state.selection {
            selectionRevision &+= 1
        }
        if workspace.viewport != state.viewport {
            viewportRevision &+= 1
        }
        workspace = state
        syncColorAdjustmentSessionToCurrentContextIfNeeded()
        syncCurveAdjustmentSessionToCurrentContextIfNeeded()
        let updatedSceneSnapshot = currentSceneSnapshot(for: state)
        sceneSnapshot = updatedSceneSnapshot
        scheduleNavigatorPreviewRefreshIfSourceChanged(
            previousSceneSnapshot: previousSceneSnapshot,
            currentSceneSnapshot: updatedSceneSnapshot
        )
        canUndo = bootstrap.historyController.canUndo
        canRedo = bootstrap.historyController.canRedo
        canMergeDown = state.document.activeMergeDownContext.map { !$0.destination.isAdjustmentLayer } ?? false
        canMergeVisible = state.document.mergeVisibleContext != nil
        colorPanelProxy.colorPanel = state.colorPanel
        colorPanelProxy.selectedColor = state.toolSession.selectedColor
        scheduleLuminosityCaptureIfSourceChanged(
            previousSceneSnapshot: previousSceneSnapshot,
            currentSceneSnapshot: updatedSceneSnapshot
        )
        syncSelectionOverlayProxy()
        scheduleWholeLayerInteractionBoundsRefreshIfNeeded(for: state)
    }

    /// GPU content changed without a WorkspaceState mutation. Publish only the
    /// render snapshot so high-frequency preview packets do not invalidate the
    /// entire SwiftUI inspector hierarchy. The stroke-end path performs the
    /// normal full refresh and history/capability synchronization.
    func refreshCanvasContentOnly() {
        let state = bootstrap.workspaceStore.state
        let previousSceneSnapshot = sceneSnapshot
        let updatedSceneSnapshot = currentSceneSnapshot(for: state)
        sceneSnapshot = updatedSceneSnapshot
        scheduleNavigatorPreviewRefreshIfSourceChanged(
            previousSceneSnapshot: previousSceneSnapshot,
            currentSceneSnapshot: updatedSceneSnapshot
        )
        scheduleLuminosityCaptureIfSourceChanged(
            previousSceneSnapshot: previousSceneSnapshot,
            currentSceneSnapshot: updatedSceneSnapshot
        )
    }

    /// 仅同步 toolSession 相关状态（画笔大小、不透明度、颜色等），
    /// 不触碰 GPU 纹理、缩略图缓存或 sceneSnapshot，避免滑块拖动时主线程卡顿。
    func refreshToolSessionOnly() {
        let state = bootstrap.workspaceStore.state
        workspace = state
    }

    /// 透视辅助线属于文档级 UI 状态，不应触发 Metal 场景重建或缩略图刷新。
    func refreshPerspectiveGuideOnly() {
        workspace = bootstrap.workspaceStore.state
        if let selectedPerspectiveAnchorID,
           workspace.document.perspectiveGuide?.anchors.contains(where: {
               $0.id == selectedPerspectiveAnchorID
           }) != true {
            self.selectedPerspectiveAnchorID = nil
        }
        canUndo = bootstrap.historyController.canUndo
        canRedo = bootstrap.historyController.canRedo
    }

    /// 体块参考属于文档级 UI 场景，不参与图层合成，也不应重建 Metal 画布快照。
    private func refreshBlockReferenceOnly() {
        workspace = bootstrap.workspaceStore.state
        let existingObjectIDs = Set(workspace.document.blockReferenceScene?.objects.map(\.id) ?? [])
        blockReferenceEditorState.selectedObjectIDs.formIntersection(existingObjectIDs)
        if let selectedObjectID = blockReferenceEditorState.selectedObjectID,
           !existingObjectIDs.contains(selectedObjectID) {
            blockReferenceEditorState.selectedObjectID = blockReferenceEditorState.selectedObjectIDs.first
            blockReferenceEditorState.selectedFaceIndex = nil
        }
        canUndo = bootstrap.historyController.canUndo
        canRedo = bootstrap.historyController.canRedo
    }

    func refreshDocumentOverlayOnly() {
        if workspace.selection != bootstrap.workspaceStore.state.selection {
            // Workspace-only selection history still needs its scene, mask
            // revision and outline refreshed, without rebuilding layer textures.
            refreshLightweight(reason: "history.selection")
        }
        refreshPerspectiveGuideOnly()
        let existingObjectIDs = Set(workspace.document.blockReferenceScene?.objects.map(\.id) ?? [])
        blockReferenceEditorState.selectedObjectIDs.formIntersection(existingObjectIDs)
        if let selectedObjectID = blockReferenceEditorState.selectedObjectID,
           !existingObjectIDs.contains(selectedObjectID) {
            blockReferenceEditorState.selectedObjectID = blockReferenceEditorState.selectedObjectIDs.first
            blockReferenceEditorState.selectedFaceIndex = nil
        }
    }

    func notePrimaryBrushTipDefinitionChanged() {
        strokeResetToken &+= 1
    }

    func refreshSelectionOverlayOnly() {
        syncSelectionOverlayProxy()
    }

    func showStatus(_ status: WorkspaceStatus) {
        self.status = status
        statusDismissTask?.cancel()

        statusDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.status = nil
        }
    }

    func refreshColorPanelOnly(includeSelectedColor: Bool = false) {
        let state = bootstrap.workspaceStore.state
        var updated = workspace
        updated.colorPanel = state.colorPanel
        if includeSelectedColor {
            updated.toolSession.selectedColor = state.toolSession.selectedColor
            updated.toolSession.oilPaintReservoir = state.toolSession.oilPaintReservoir
        }
        workspace = updated
        colorPanelProxy.colorPanel = state.colorPanel
        if includeSelectedColor {
            colorPanelProxy.selectedColor = state.toolSession.selectedColor
        }
    }

    @MainActor
    final class ColorPanelProxy: ObservableObject {
        @Published var colorPanel: ColorPanelState = .stageOneDefault
        @Published var selectedColor: RGBAColor = .init(red: 0, green: 0, blue: 0, alpha: 1)
    }

    private(set) lazy var colorPanelProxy: ColorPanelProxy = {
        let proxy = ColorPanelProxy()
        proxy.colorPanel = workspace.colorPanel
        proxy.selectedColor = workspace.toolSession.selectedColor
        return proxy
    }()

    @MainActor
    final class NavigatorPreviewProxy: ObservableObject {
        @Published var sceneSnapshot: CanvasSceneSnapshot
        @Published var redrawRevision: UInt64 = 0

        init(sceneSnapshot: CanvasSceneSnapshot) {
            self.sceneSnapshot = sceneSnapshot
        }
    }

    private(set) lazy var navigatorPreviewProxy: NavigatorPreviewProxy = {
        NavigatorPreviewProxy(sceneSnapshot: navigatorSceneSnapshot)
    }()

    // 选区 overlay 专用代理
    // CanvasContainerView 里的 SelectionOverlay 只订阅它
    // 选区拖动时只有 overlay 重绘，MetalCanvasHost 完全不受影响
    final class SelectionOverlayProxy: ObservableObject {
        let maskCacheNamespace = UUID()
        @Published var displayShape: SelectionShape?
        @Published var committedShape: SelectionShape?
        @Published var inProgressShape: SelectionShape?
        @Published var committedShapeRevision: UInt64 = 0
        @Published var isHiddenForTransientAdjustment: Bool = false
        @Published var activeCombineMode: SelectionCombineMode = .replace
        @Published var isApplyingTransformCommit: Bool = false
        @Published var isTransformingSelection: Bool = false
        @Published var activeTool: ToolKind = .brush
        @Published var isRefinementPreview = false
        @Published var smartSelectionDisplayMode: SmartSelectionDisplayMode = .tint
        @Published var transformPreviewOffset: CanvasPoint = .init(x: 0, y: 0)
        @Published var selectionMovePreviewOffset: CanvasPoint = .init(x: 0, y: 0)
        @Published var hidesImplicitFreeTransformSelectionOverlay: Bool = false
        @Published var isFreeTransformDragging: Bool = false
        @Published var activeFreeTransformInteractionMode: FreeTransformInteractionMode?
        @Published var redrawRevision: UInt64 = 0
    }

    private(set) lazy var selectionOverlayProxy: SelectionOverlayProxy = {
        SelectionOverlayProxy()
    }()

    func refreshSceneForInteractionBounds() {
        sceneSnapshot = currentSceneSnapshot(for: workspace)
    }

    func refreshDrawingTimeMetadata() {
        workspace.document.metadata = bootstrap.workspaceStore.state.document.metadata
    }
}
