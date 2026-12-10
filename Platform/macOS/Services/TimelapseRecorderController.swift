import AVFoundation
import CryptoKit
import CoreVideo
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

enum RecorderFrameFormat: String, CaseIterable, Identifiable, Sendable {
    case jpeg = "JPEG"
    case png = "PNG"

    var id: String { rawValue }

    var fileExtension: String {
        switch self {
        case .jpeg: return "jpg"
        case .png: return "png"
        }
    }

    var utType: UTType {
        switch self {
        case .jpeg: return .jpeg
        case .png: return .png
        }
    }
}

enum RecorderResolutionScale: String, CaseIterable, Identifiable, Sendable {
    case full = "原始"
    case half = "减半"
    case quarter = "四分之一"

    var id: String { rawValue }

    var divisor: Int {
        switch self {
        case .full: return 1
        case .half: return 2
        case .quarter: return 4
        }
    }

    var displayName: String {
        switch self {
        case .full: return "原始"
        case .half: return "减半"
        case .quarter: return "四分之一"
        }
    }
}

private final class RecorderSerializerBox: @unchecked Sendable {
    let value: LayerTextureSerializer

    init(_ value: LayerTextureSerializer) {
        self.value = value
    }
}

@MainActor
final class TimelapseRecorderController: ObservableObject {
    private static let maxPendingJobs = 3

    @Published var outputDirectory: URL? {
        didSet {
            persistOutputDirectory()
            if !currentDocumentName.isEmpty {
                syncCurrentDocument(documentName: currentDocumentName, documentFileURL: currentDocumentFileURL)
            }
        }
    }
    @Published var captureInterval: Double = 5 { didSet { persistSettings() } }
    @Published var frameFormat: RecorderFrameFormat = .jpeg { didSet { persistSettings() } }
    @Published var qualityPercent: Double = 60 { didSet { persistSettings() } }
    @Published var resolutionScale: RecorderResolutionScale = .half { didSet { persistSettings() } }
    @Published var autoStart = false { didSet { persistSettings() } }
    @Published var exportFPS: Double = 12 { didSet { persistSettings() } }
    @Published var exportLeadInSeconds: Double = 0 { didSet { persistSettings() } }
    @Published var exportTailHoldSeconds: Double = 2 { didSet { persistSettings() } }
    @Published private(set) var isRecording = false
    @Published private(set) var currentDocumentName = ""
    @Published private(set) var currentSessionDirectory: URL?
    @Published private(set) var savedFrameCount = 0
    @Published private(set) var pendingJobCount = 0
    @Published private(set) var droppedFrameCount = 0
    @Published private(set) var isExportingVideo = false
    @Published private(set) var lastExportedVideoURL: URL?
    @Published private(set) var lastFailureMessage: String?

    private let workspaceStore: WorkspaceStore
    private let serializer: LayerTextureSerializer
    private let writerQueue = DispatchQueue(label: "ArtFlex.Recorder.Writer", qos: .utility)
    private let defaults: UserDefaults
    private static let outputDirectoryBookmarkKey = "ArtFlex.TimelapseRecorder.OutputDirectoryBookmark"
    private static let settingsKey = "ArtFlex.TimelapseRecorder.Settings"

    private var captureTimer: Timer?
    private var pendingRevision: UInt64?
    private var lastCapturedRevision: UInt64?
    private var lastCaptureDate: Date?
    private var nextFrameIndex = 0
    private var currentDocumentFileURL: URL?
    private var currentDocumentID: UUID?
    private var reservedFrameIndices: [URL: Int] = [:]
    private var autoStartSuspended = false
    private var recordingID = UUID()

    var captureComposite: (() throws -> CanvasCompositeSubmission)?
    var shouldDeferCapture: (() -> Bool)?
    var onBecameIdle: (() -> Void)?

    init(
        workspaceStore: WorkspaceStore,
        serializer: LayerTextureSerializer,
        defaults: UserDefaults = .standard
    ) {
        self.workspaceStore = workspaceStore
        self.serializer = serializer
        self.defaults = defaults
        self.outputDirectory = Self.restoreOutputDirectory(from: defaults)
        if let settings = defaults.dictionary(forKey: Self.settingsKey) {
            func number(_ key: String, default fallback: Double, range: ClosedRange<Double>) -> Double {
                guard let value = settings[key] as? Double, value.isFinite else { return fallback }
                return min(max(value, range.lowerBound), range.upperBound)
            }
            captureInterval = number("interval", default: 5, range: 1...10)
            qualityPercent = number("quality", default: 60, range: 20...100)
            frameFormat = RecorderFrameFormat(rawValue: settings["format"] as? String ?? "") ?? .jpeg
            resolutionScale = RecorderResolutionScale(rawValue: settings["scale"] as? String ?? "") ?? .half
            autoStart = settings["autoStart"] as? Bool ?? false
            exportFPS = number("fps", default: 12, range: 6...30)
            exportLeadInSeconds = number("leadIn", default: 0, range: 0...5)
            exportTailHoldSeconds = number("tailHold", default: 2, range: 0...5)
        }
    }

    var outputDirectoryPath: String {
        outputDirectory?.path ?? ""
    }

    var currentSessionName: String {
        currentSessionDirectory?.lastPathComponent ?? "未准备会话"
    }

    var canExportVideo: Bool {
        currentSessionDirectory != nil && savedFrameCount > 0 && !isRecording && !isBusy
    }

    var isBusy: Bool {
        pendingJobCount > 0 || isExportingVideo
    }

    func syncCurrentDocument(documentName: String, documentFileURL: URL? = nil) {
        let documentID = workspaceStore.state.document.metadata.drawingStatsID
        let sameDocument = currentDocumentID == documentID
        let firstSave = sameDocument && currentDocumentFileURL == nil && documentFileURL != nil
        currentDocumentName = documentName
        currentDocumentFileURL = documentFileURL
        currentDocumentID = documentID
        if !sameDocument { autoStartSuspended = false }

        if let root = outputDirectory, let session = currentSessionDirectory, sameDocument,
           session.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path {
            // Remember the original directory before an untitled painting acquires a file name.
            // A copied project at another path gets its own session.
            if firstSave, let file = documentFileURL, isRecording || savedFrameCount > 0 || pendingJobCount > 0 {
                defaults.set(session.lastPathComponent, forKey: sessionBindingKey(root: root, file: file, documentID: documentID))
            }
            if isRecording { return }
        }
        let directory = outputDirectory.map {
            sessionDirectoryURL(rootDirectory: $0, documentName: documentName, documentFileURL: documentFileURL)
        }
        if sameDocument, directory == currentSessionDirectory { return }
        captureTimer?.invalidate()
        captureTimer = nil
        pendingRevision = nil
        lastCapturedRevision = nil
        lastCaptureDate = nil
        guard let directory else {
            currentSessionDirectory = nil
            savedFrameCount = 0
            nextFrameIndex = 0
            return
        }

        do {
            currentSessionDirectory = directory
            lastExportedVideoURL = nil
            lastFailureMessage = nil
            droppedFrameCount = 0
            try refreshFrames(in: directory)
        } catch {
            currentSessionDirectory = nil
            savedFrameCount = 0
            nextFrameIndex = 0
            lastFailureMessage = "无法读取录像目录：\(error.localizedDescription)"
        }
    }

    @discardableResult
    func startRecording(documentName: String, documentFileURL: URL? = nil) throws -> URL {
        syncCurrentDocument(documentName: documentName, documentFileURL: documentFileURL)

        if isRecording, let currentSessionDirectory {
            return currentSessionDirectory
        }

        guard outputDirectory != nil, let sessionDirectory = currentSessionDirectory else {
            throw CocoaError(.fileNoSuchFile)
        }
        guard !isExportingVideo else { throw CocoaError(.fileWriteUnknown) }
        try FileManager.default.createDirectory(at: sessionDirectory, withIntermediateDirectories: true)

        if pendingJobCount == 0 { try refreshFrames(in: sessionDirectory) }
        recordingID = UUID()
        isRecording = true
        autoStartSuspended = false
        droppedFrameCount = 0
        pendingRevision = 0
        lastCapturedRevision = nil
        lastCaptureDate = nil
        lastExportedVideoURL = nil
        lastFailureMessage = nil
        captureTimer?.invalidate()
        captureTimer = nil
        capturePendingFrame()
        guard isRecording else {
            throw CanvasResourceError(message: lastFailureMessage ?? "无法开始录像")
        }
        return sessionDirectory
    }

    func stopRecording(suppressAutoStart: Bool = false) {
        isRecording = false
        if suppressAutoStart { autoStartSuspended = true }
        captureTimer?.invalidate()
        captureTimer = nil
        // Capture an immutable composite now, before a caller replaces the document.
        // One final job may exceed the normal queue limit; it must not be dropped.
        capturePendingFrame(isFinalFrame: true)
    }

    func noteCanvasChanged(revision: UInt64, documentName: String, documentFileURL: URL? = nil) {
        guard outputDirectory != nil else { return }

        if !isRecording {
            guard autoStart, !autoStartSuspended else { return }
            do {
                _ = try startRecording(documentName: documentName, documentFileURL: documentFileURL)
            } catch {
                autoStartSuspended = true
                lastFailureMessage = "无法自动开始录像：\(error.localizedDescription)"
            }
        }

        guard isRecording else { return }

        pendingRevision = revision
        scheduleCapture()
    }

    func exportCurrentSessionVideo(
        to outputURL: URL,
        fps: Int,
        leadInSeconds: Double,
        tailHoldSeconds: Double,
        completion: @Sendable @escaping (Result<URL, Error>) -> Void
    ) {
        guard canExportVideo, let sessionDirectory = currentSessionDirectory else {
            completion(.failure(CocoaError(.fileNoSuchFile)))
            return
        }

        guard fps > 0, fps <= Int(Int32.max), leadInSeconds.isFinite, tailHoldSeconds.isFinite,
              (0...5).contains(leadInSeconds), (0...5).contains(tailHoldSeconds) else {
            completion(.failure(CanvasResourceError(message: "视频帧率或停留时间无效")))
            return
        }
        isExportingVideo = true
        writerQueue.async {
            let result = Self.exportVideo(
                from: sessionDirectory,
                to: outputURL,
                fps: fps,
                leadInSeconds: leadInSeconds,
                tailHoldSeconds: tailHoldSeconds
            )
            DispatchQueue.main.async {
                self.isExportingVideo = false
                if case .success(let url) = result {
                    if self.currentSessionDirectory == sessionDirectory {
                        self.lastExportedVideoURL = url
                    }
                }
                completion(result)
                self.notifyIfIdle()
            }
        }
    }

    private func scheduleCapture() {
        guard pendingRevision != nil else { return }

        captureTimer?.invalidate()
        let now = Date()
        let elapsed = lastCaptureDate.map { now.timeIntervalSince($0) } ?? captureInterval
        let delay = max(0, captureInterval - elapsed)

        if delay <= 0.001 {
            capturePendingFrame()
            return
        }

        scheduleCaptureTimer(after: delay)
    }

    private func scheduleCaptureTimer(after delay: TimeInterval) {
        captureTimer?.invalidate()
        let id = recordingID
        captureTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRecording, self.recordingID == id else { return }
                self.captureTimer = nil
                self.capturePendingFrame()
            }
        }
    }

    private func persistOutputDirectory() {
        guard let outputDirectory else {
            defaults.removeObject(forKey: Self.outputDirectoryBookmarkKey)
            return
        }

        do {
            let bookmark = try outputDirectory.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            defaults.set(bookmark, forKey: Self.outputDirectoryBookmarkKey)
        } catch {
            defaults.set(outputDirectory.path, forKey: Self.outputDirectoryBookmarkKey)
        }
    }

    private func persistSettings() {
        defaults.set([
            "interval": captureInterval, "format": frameFormat.rawValue,
            "quality": qualityPercent, "scale": resolutionScale.rawValue,
            "autoStart": autoStart, "fps": exportFPS,
            "leadIn": exportLeadInSeconds, "tailHold": exportTailHoldSeconds
        ], forKey: Self.settingsKey)
    }

    private static func restoreOutputDirectory(from defaults: UserDefaults) -> URL? {
        if let bookmark = defaults.data(forKey: outputDirectoryBookmarkKey) {
            var isStale = false
            if let url = try? URL(
                resolvingBookmarkData: bookmark,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                return url
            }
        }

        if let legacyPath = defaults.string(forKey: outputDirectoryBookmarkKey) {
            return URL(fileURLWithPath: legacyPath)
        }

        return nil
    }

    private func capturePendingFrame(isFinalFrame: Bool = false) {
        guard let revision = pendingRevision, revision != lastCapturedRevision,
              let sessionDirectory = currentSessionDirectory else { return }
        if !isFinalFrame && (shouldDeferCapture?() == true || pendingJobCount >= Self.maxPendingJobs) {
            scheduleCaptureTimer(after: 0.75)
            return
        }
        let capture: CanvasCompositeSubmission
        do {
            guard Self.hasSafeDiskReserve(at: sessionDirectory) else {
                throw CanvasResourceError(message: "磁盘可用空间低于 512 MB")
            }
            guard nextFrameIndex < Int.max else { throw CanvasResourceError(message: "录像帧编号已用尽") }
            guard let captureComposite else { throw CanvasResourceError(message: "画布尚未准备好") }
            capture = try captureComposite()
        } catch {
            stopAfterCaptureFailure(error)
            return
        }

        pendingRevision = nil
        lastCapturedRevision = revision
        lastCaptureDate = Date()

        let format = frameFormat
        let scale = resolutionScale
        let quality = qualityPercent

        let frameIndex = nextFrameIndex
        nextFrameIndex += 1
        reservedFrameIndices[sessionDirectory] = nextFrameIndex
        pendingJobCount += 1

        let outputURL = sessionDirectory.appendingPathComponent(
            String(format: "frame_%06lld.%@", Int64(frameIndex), format.fileExtension)
        )
        let serializer = RecorderSerializerBox(self.serializer)
        let id = recordingID

        writerQueue.async {
            let result = Result {
                let snapshot = try serializer.value.downsampledSnapshot(texture: capture.completedTexture(), divisor: scale.divisor)
                let image = try OpaqueCanvasImage.make(from: snapshot)
                try Self.writeImage(
                    image,
                    to: outputURL,
                    format: format,
                    qualityPercent: quality
                )
            }

            DispatchQueue.main.async {
                self.pendingJobCount = max(0, self.pendingJobCount - 1)
                if self.currentSessionDirectory == sessionDirectory {
                    if case .success = result {
                        self.savedFrameCount += 1
                    } else if case .failure(let error) = result {
                        if self.recordingID == id {
                            self.stopAfterCaptureFailure(error)
                        } else {
                            self.droppedFrameCount += 1
                            self.lastFailureMessage = "上一段录像有一帧写入失败：\(error.localizedDescription)"
                        }
                    }
                }
                self.notifyIfIdle()
            }
        }
    }

    private func notifyIfIdle() {
        guard !isBusy else { return }
        onBecameIdle?()
    }

    nonisolated private static func hasSafeDiskReserve(at url: URL) -> Bool {
        guard let available = try? url.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]
        ).volumeAvailableCapacityForImportantUsage else {
            return true
        }
        return available >= 512 * 1024 * 1024
    }

    private func stopAfterCaptureFailure(_ error: Error) {
        isRecording = false
        autoStartSuspended = true
        captureTimer?.invalidate()
        captureTimer = nil
        pendingRevision = nil
        droppedFrameCount += 1
        lastFailureMessage = "录像已停止：\(error.localizedDescription)"
    }

    private func sessionBindingKey(root: URL, file: URL, documentID: UUID) -> String {
        let identity = [root.standardizedFileURL.path, file.standardizedFileURL.path, documentID.uuidString]
            .joined(separator: "\0")
        let hash = SHA256.hash(data: Data(identity.utf8))
        return "ArtFlex.TimelapseRecorder.Session." + hash.map { String(format: "%02x", $0) }.joined()
    }

    private func sessionDirectoryURL(rootDirectory: URL, documentName: String, documentFileURL: URL?) -> URL {
        let safeName = documentName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        let baseName = safeName.isEmpty ? "Untitled" : safeName
        let folderName: String
        if let documentFileURL {
            let key = sessionBindingKey(root: rootDirectory, file: documentFileURL, documentID: workspaceStore.state.document.metadata.drawingStatsID)
            if let name = defaults.string(forKey: key), !name.isEmpty, name != ".", name != "..",
               name == (name as NSString).lastPathComponent {
                let directory = rootDirectory.appendingPathComponent(name, isDirectory: true)
                if (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { return directory }
            }
            folderName = "\(baseName)-\(Self.shortPathHash(for: documentFileURL))"
        } else {
            folderName = "\(baseName)-\(workspaceStore.state.document.metadata.drawingStatsID.uuidString.prefix(8).lowercased())"
        }
        // Merely opening a painting or inspecting this panel must not create folders.
        return rootDirectory.appendingPathComponent(folderName, isDirectory: true)
    }

    nonisolated private static func shortPathHash(for url: URL) -> String {
        let normalizedPath = url.standardizedFileURL.path.precomposedStringWithCanonicalMapping.lowercased()
        let digest = Insecure.MD5.hash(data: Data(normalizedPath.utf8))
        return digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func writeImage(
        _ image: CGImage,
        to fileURL: URL,
        format: RecorderFrameFormat,
        qualityPercent: Double
    ) throws {
        let temporaryURL = fileURL.deletingLastPathComponent()
            .appendingPathComponent(".recorder-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporaryURL) }
        guard
            let destination = CGImageDestinationCreateWithURL(
                temporaryURL as CFURL,
                format.utType.identifier as CFString,
                1,
                nil
            )
        else {
            throw CocoaError(.fileWriteUnknown)
        }

        let clampedQuality = min(max(qualityPercent / 100, 0), 1)
        let properties: CFDictionary?
        switch format {
        case .jpeg:
            properties = [
                kCGImageDestinationLossyCompressionQuality: clampedQuality
            ] as CFDictionary
        case .png:
            properties = nil
        }

        CGImageDestinationAddImage(destination, image, properties)
        if !CGImageDestinationFinalize(destination) {
            throw CocoaError(.fileWriteUnknown)
        }
        // Only complete images become visible to the exporter. moveItem refuses
        // to overwrite an existing frame, even if a second app uses this folder.
        try FileManager.default.moveItem(at: temporaryURL, to: fileURL)
    }

    nonisolated private static func exportVideo(
        from sessionDirectory: URL,
        to outputURL: URL,
        fps: Int,
        leadInSeconds: Double,
        tailHoldSeconds: Double
    ) -> Result<URL, Error> {
        Result {
            let frameURLs = try sortedFrames(in: sessionDirectory).map(\.url)
            guard let firstURL = frameURLs.first else {
                throw CocoaError(.fileNoSuchFile)
            }

            guard
                let source = CGImageSourceCreateWithURL(firstURL as CFURL, nil),
                let firstImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
            else {
                throw CocoaError(.fileReadCorruptFile)
            }

            let temporaryURL = outputURL.deletingLastPathComponent()
                .appendingPathComponent(".recorder-export-\(UUID().uuidString).mp4")
            defer { try? FileManager.default.removeItem(at: temporaryURL) }
            let writer = try AVAssetWriter(outputURL: temporaryURL, fileType: .mp4)
            defer { if writer.status == .writing { writer.cancelWriting() } }
            let settings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: firstImage.width,
                AVVideoHeightKey: firstImage.height
            ]
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            input.expectsMediaDataInRealTime = false

            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
                kCVPixelBufferWidthKey as String: firstImage.width,
                kCVPixelBufferHeightKey as String: firstImage.height
            ]
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: input,
                sourcePixelBufferAttributes: attributes
            )

            guard writer.canAdd(input) else {
                throw CocoaError(.fileWriteUnknown)
            }

            writer.add(input)
            guard writer.startWriting() else {
                throw writer.error ?? CocoaError(.fileWriteUnknown)
            }
            writer.startSession(atSourceTime: .zero)

            let leadInFrames = max(0, Int((leadInSeconds * Double(fps)).rounded()))
            let tailHoldFrames = max(0, Int((tailHoldSeconds * Double(fps)).rounded()))
            var presentationIndex = 0

            func appendFrame(url: URL) throws {
                try autoreleasepool {
                    let deadline = ProcessInfo.processInfo.systemUptime + 30
                    while !input.isReadyForMoreMediaData {
                        guard writer.status == .writing,
                              ProcessInfo.processInfo.systemUptime < deadline else {
                            throw writer.error ?? CocoaError(.fileWriteUnknown)
                        }
                        Thread.sleep(forTimeInterval: 0.002)
                    }

                    guard
                        let frameSource = CGImageSourceCreateWithURL(url as CFURL, nil),
                        let frameImage = CGImageSourceCreateImageAtIndex(frameSource, 0, nil),
                        let pixelBuffer = makePixelBuffer(
                            from: frameImage,
                            width: firstImage.width,
                            height: firstImage.height
                        )
                    else {
                        throw CocoaError(.fileReadCorruptFile)
                    }

                    let presentationTime = CMTime(value: Int64(presentationIndex), timescale: CMTimeScale(fps))
                    guard adaptor.append(pixelBuffer, withPresentationTime: presentationTime) else {
                        throw writer.error ?? CocoaError(.fileWriteUnknown)
                    }
                    presentationIndex += 1
                }
            }

            for _ in 0..<leadInFrames {
                try appendFrame(url: firstURL)
            }
            for url in frameURLs {
                try appendFrame(url: url)
            }
            if let lastURL = frameURLs.last {
                for _ in 0..<tailHoldFrames {
                    try appendFrame(url: lastURL)
                }
            }

            input.markAsFinished()
            let semaphore = DispatchSemaphore(value: 0)
            writer.finishWriting {
                semaphore.signal()
            }
            guard semaphore.wait(timeout: .now() + 60) == .success else {
                writer.cancelWriting()
                throw CocoaError(.fileWriteUnknown)
            }

            guard writer.status == .completed else {
                throw writer.error ?? CocoaError(.fileWriteUnknown)
            }
            if FileManager.default.fileExists(atPath: outputURL.path) {
                _ = try FileManager.default.replaceItemAt(outputURL, withItemAt: temporaryURL)
            } else {
                try FileManager.default.moveItem(at: temporaryURL, to: outputURL)
            }

            return outputURL
        }
    }

    private func refreshFrames(in directory: URL) throws {
        let frames = FileManager.default.fileExists(atPath: directory.path) ? try Self.sortedFrames(in: directory) : []
        savedFrameCount = frames.count
        let last = frames.last?.index ?? -1
        nextFrameIndex = max(last == .max ? last : last + 1, reservedFrameIndices[directory] ?? 0)
    }

    nonisolated static func sortedFrames(in directory: URL) throws -> [(index: Int, url: URL)] {
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey])
        return try urls.compactMap { url -> (index: Int, url: URL)? in
            let stem = url.deletingPathExtension().lastPathComponent
            guard stem.hasPrefix("frame_"), ["jpg", "jpeg", "png"].contains(url.pathExtension.lowercased()) else { return nil }
            let suffix = stem.dropFirst("frame_".count)
            guard !suffix.isEmpty, suffix.utf8.allSatisfy({ (48...57).contains($0) }), let index = Int(suffix),
                  try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { return nil }
            return (index, url)
        }.sorted {
            $0.index == $1.index ? $0.url.lastPathComponent < $1.url.lastPathComponent : $0.index < $1.index
        }
    }

    nonisolated private static func makePixelBuffer(
        from image: CGImage,
        width: Int,
        height: Int
    ) -> CVPixelBuffer? {
        var pixelBuffer: CVPixelBuffer?
        let attributes: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32ARGB,
            attributes as CFDictionary,
            &pixelBuffer
        )

        guard status == kCVReturnSuccess, let pixelBuffer else {
            return nil
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard
            let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer),
            let context = CGContext(
                data: baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
            )
        else {
            return nil
        }

        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        let scale = min(
            CGFloat(width) / CGFloat(max(image.width, 1)),
            CGFloat(height) / CGFloat(max(image.height, 1))
        )
        let drawWidth = CGFloat(image.width) * scale
        let drawHeight = CGFloat(image.height) * scale
        context.draw(
            image,
            in: CGRect(
                x: (CGFloat(width) - drawWidth) / 2,
                y: (CGFloat(height) - drawHeight) / 2,
                width: drawWidth,
                height: drawHeight
            )
        )
        return pixelBuffer
    }
}
