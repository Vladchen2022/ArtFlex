import AppKit
import Combine
import SwiftUI

@main
struct ArtFlexApp: App {
    @NSApplicationDelegateAdaptor(ArtFlexApplicationDelegate.self)
    private var appDelegate

    @StateObject private var launchState: ArtFlexLaunchState
    @StateObject private var presentationState = AppPresentationState()

    init() {
        _launchState = StateObject(wrappedValue: ArtFlexLaunchState())
    }

    var body: some Scene {
        Window("ArtFlex", id: "main") {
            if let documents = launchState.documents {
                DocumentSessionWorkspace(documents: documents, presentationState: presentationState,
                    onCanvasReady: { appDelegate.canvasDidBecomeReady(viewModel: $0) })
                    .artFlexAppearance()
                    .frame(minWidth: 960, minHeight: 700)
                    .onAppear {
                        appDelegate.documents = documents
                        appDelegate.viewModel = documents.active
                        let delegate = appDelegate
                        documents.onActiveChange = { [weak delegate] in delegate?.viewModel = $0 }
                    }
                    .onOpenURL { appDelegate.receiveExternalProjectOpenURL($0) }
            } else {
                ArtFlexLaunchFailureView(
                    message: launchState.errorMessage ?? "ArtFlex 初始化失败"
                )
                .frame(minWidth: 520, minHeight: 300)
            }
        }
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("关于 ArtFlex") { AppBuildIdentity.showAbout() }
            }
            CommandGroup(replacing: .appSettings) {
                Button("设置…") {
                    presentationState.presentSettingsSheet()
                }
                .keyboardShortcut(",", modifiers: [.command])
            }
            CommandGroup(replacing: .newItem) { menuItems(.file) }
            CommandGroup(replacing: .saveItem) { menuItems(.save) }
            CommandGroup(replacing: .undoRedo) { menuItems(.history) }
            CommandGroup(after: .pasteboard) { menuItems(.editing) }
            CommandMenu("图层") { menuItems(.layers) }
            CommandMenu("选区") { menuItems(.selection) }
            CommandGroup(after: .toolbar) { menuItems(.view) }
        }
    }

    @ViewBuilder private func menuItems(_ section: WorkspaceMenuSection) -> some View {
        if let documents = launchState.documents {
            ArtFlexMenuItems(documents: documents, section: section)
        }
    }
}

@MainActor
private final class ArtFlexLaunchState: ObservableObject {
    let documents: DocumentSessionController?
    var viewModel: WorkspaceViewModel? { documents?.active }
    private var relay: AnyCancellable?
    let errorMessage: String?

    init() {
        do {
            let recoveryRoot = AppBootstrap.testPersistenceRootURL()?.appendingPathComponent("Recovery")
                ?? PersistenceController.defaultRecoveryRootURL()
            let bootstrap = try AppBootstrap(persistenceRecoveryRootURL: recoveryRoot
                .appendingPathComponent("Documents").appendingPathComponent(UUID().uuidString))
            let viewModel = WorkspaceViewModel(bootstrap: bootstrap)
            bootstrap.drawingStatsController.milestoneHandler = { [weak viewModel] milestone in
                viewModel?.showDrawingStatsMilestone(milestone)
            }
            self.documents = DocumentSessionController(bootstrap: bootstrap, model: viewModel, recoveryCatalogRoot: recoveryRoot)
            self.errorMessage = nil
            relay = documents?.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
        } catch {
            self.documents = nil
            self.errorMessage = error.localizedDescription
        }
    }
}

private struct ArtFlexLaunchFailureView: View {
    let message: String

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 40))
                .foregroundStyle(.orange)
            Text("ArtFlex 无法启动")
                .font(.title2.weight(.semibold))
            Text(message)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 420)
                .textSelection(.enabled)
            Button("退出") {
                NSApp.terminate(nil)
            }
            .keyboardShortcut(.defaultAction)
        }
        .padding(36)
    }
}

@MainActor
final class ArtFlexApplicationDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    weak var documents: DocumentSessionController? {
        didSet {
            DispatchQueue.main.async { [weak self] in
                self?.openPendingExternalProjectsIfNeeded()
            }
        }
    }
    private func confirmDocumentsClose(_ completion: @escaping (Bool) -> Void) {
        if let documents { documents.confirmCloseAll(completion: completion) }
        else if let viewModel { viewModel.confirmCloseOrQuitIfNeeded(completion: completion) }
        else { completion(true) }
    }
    weak var viewModel: WorkspaceViewModel?
    private var isApprovingTermination = false
    var terminationReplyHandler: (NSApplication, Bool) -> Void = { $0.reply(toApplicationShouldTerminate: $1) }
    var requestApplicationTermination: (NSWindow) -> Void = { NSApp.terminate($0) }
    private var isTerminationRequestPending = false
    private var isCanvasReady = false
    private var externalProjectOpenRequests = ExternalProjectOpenRequestBuffer()

    func application(_ application: NSApplication, open urls: [URL]) {
        _ = receiveExternalProjectOpenRequest(urls)
    }

    func application(_ application: NSApplication, openFile filename: String) -> Bool {
        receiveExternalProjectOpenRequest([URL(fileURLWithPath: filename)])
    }

    func application(_ application: NSApplication, openFiles filenames: [String]) {
        let didAcceptRequest = receiveExternalProjectOpenRequest(
            filenames.map { URL(fileURLWithPath: $0) }
        )
        application.reply(toOpenOrPrint: didAcceptRequest ? .success : .failure)
    }

    func receiveExternalProjectOpenURL(_ url: URL) {
        _ = receiveExternalProjectOpenRequest([url])
    }

    func canvasDidBecomeReady(viewModel: WorkspaceViewModel) {
        self.viewModel = viewModel
        isCanvasReady = true
        DispatchQueue.main.async { [weak self] in
            self?.openPendingExternalProjectsIfNeeded()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        applyApplicationIconIfAvailable()

        DispatchQueue.main.async {
            if let window = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" }) {
                Self.applyWindowChrome(to: window)
                window.delegate = self
                window.makeKeyAndOrderFront(nil)
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        NSApp.windows.filter { $0.identifier?.rawValue == "main" }.forEach {
            Self.applyWindowChrome(to: $0)
            // Do not replace the system file panel / editor sheet's delegate.
            $0.delegate = self
        }
    }

    func applicationDidResignActive(_ notification: Notification) {
        if let documents { documents.sessions.forEach { $0.model.applicationDidResignActiveForPersistence() } }
        else { viewModel?.applicationDidResignActiveForPersistence() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isApprovingTermination { return .terminateNow }
        guard viewModel != nil else {
            return .terminateNow
        }

        guard !isTerminationRequestPending else { return .terminateLater }
        isTerminationRequestPending = true
        MainRunLoopDelivery.perform { [self] in
            confirmDocumentsClose { [self] allowed in
                isTerminationRequestPending = false
                isApprovingTermination = allowed
                terminationReplyHandler(sender, allowed)
                if !allowed { openPendingExternalProjectsIfNeeded() }
            }
        }
        return .terminateLater
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender.identifier?.rawValue == "main", viewModel != nil, !isApprovingTermination else {
            return true
        }
        // Closing the single project window follows the same save/discard/cancel
        // decision as Quit. An accepted decision never leaves disposed tabs behind.
        if !isTerminationRequestPending { requestApplicationTermination(sender) }
        return false
    }

    func windowDidResignKey(_ notification: Notification) {
        viewModel?.pauseDrawingStatsTracking()
    }

    private func openPendingExternalProjectsIfNeeded() {
        guard isCanvasReady, !isTerminationRequestPending, !isApprovingTermination,
              let documents, !externalProjectOpenRequests.urls.isEmpty else { return }
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first { $0.identifier?.rawValue == "main" }?.makeKeyAndOrderFront(nil)
        documents.enqueueProjectOpens(externalProjectOpenRequests.takeAll())
    }

    @discardableResult
    private func receiveExternalProjectOpenRequest(_ urls: [URL]) -> Bool {
        guard externalProjectOpenRequests.append(urls) else { return false }
        openPendingExternalProjectsIfNeeded()
        return true
    }

    @MainActor
    private static func applyWindowChrome(to window: NSWindow) {
        let chromeColor = NSColor(calibratedRed: 0.11, green: 0.11, blue: 0.12, alpha: 1)
        window.titlebarAppearsTransparent = true
        window.backgroundColor = chromeColor
        window.isOpaque = true
    }

    @MainActor
    private func applyApplicationIconIfAvailable() {
        let candidateURLs: [URL?] = [
            Bundle.main.url(forResource: "AppIcon", withExtension: "png"),
            Bundle.main.resourceURL?.appendingPathComponent("ArtFlex_ArtFlex.bundle/Contents/Resources/AppIcon.png"),
            Bundle.allBundles.first(where: {
                $0.bundleURL.lastPathComponent == "ArtFlex_ArtFlex.bundle"
            })?.url(forResource: "AppIcon", withExtension: "png")
        ]

        for candidateURL in candidateURLs {
            guard let candidateURL,
                  FileManager.default.fileExists(atPath: candidateURL.path),
                  let iconImage = NSImage(contentsOf: candidateURL) else {
                continue
            }
            NSApp.applicationIconImage = iconImage
            return
        }
    }
}
