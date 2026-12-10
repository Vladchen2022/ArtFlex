import Foundation

enum ProjectArchiveCompression: String, Codable, Sendable, Equatable {
    case none
    case zlib
}

enum ProjectArchivePixelFormat: String, Codable, Sendable, Equatable {
    case premultipliedBGRA8SRGB
    case premultipliedRGBA16FloatLinear

    var encoding: CanvasPixelEncoding {
        switch self {
        case .premultipliedBGRA8SRGB: .premultipliedBGRA8SRGB
        case .premultipliedRGBA16FloatLinear: .premultipliedRGBA16FloatLinear
        case .grayscale8Unorm: .grayscale8
        }
    }
    case grayscale8Unorm
}

struct ProjectArchiveAssetDescriptor: Codable, Sendable, Equatable {
    var relativePath: String
    var compression: ProjectArchiveCompression
    var storedByteCount: Int
    var uncompressedByteCount: Int
    var sha256: String
}

struct ProjectArchiveLayerDescriptor: Codable, Sendable, Equatable {
    var layerID: LayerID
    var resourceKind: LayerHistoryResourceKind
    var originX: Int
    var originY: Int
    var width: Int
    var height: Int
    var bytesPerRow: Int
    var pixelFormat: ProjectArchivePixelFormat
    var asset: ProjectArchiveAssetDescriptor

    enum CodingKeys: String, CodingKey {
        case layerID
        case resourceKind
        case originX
        case originY
        case width
        case height
        case bytesPerRow
        case pixelFormat
        case asset
    }

    init(
        layerID: LayerID,
        resourceKind: LayerHistoryResourceKind = .content,
        originX: Int,
        originY: Int,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        pixelFormat: ProjectArchivePixelFormat,
        asset: ProjectArchiveAssetDescriptor
    ) {
        self.layerID = layerID
        self.resourceKind = resourceKind
        self.originX = originX
        self.originY = originY
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
        self.pixelFormat = pixelFormat
        self.asset = asset
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        layerID = try container.decode(LayerID.self, forKey: .layerID)
        resourceKind = try container.decodeIfPresent(
            LayerHistoryResourceKind.self,
            forKey: .resourceKind
        ) ?? .content
        originX = try container.decode(Int.self, forKey: .originX)
        originY = try container.decode(Int.self, forKey: .originY)
        width = try container.decode(Int.self, forKey: .width)
        height = try container.decode(Int.self, forKey: .height)
        bytesPerRow = try container.decode(Int.self, forKey: .bytesPerRow)
        pixelFormat = try container.decode(ProjectArchivePixelFormat.self, forKey: .pixelFormat)
        asset = try container.decode(ProjectArchiveAssetDescriptor.self, forKey: .asset)
    }
}

struct ProjectArchiveReferenceImageEntry: Codable, Sendable, Equatable {
    var descriptor: ProjectReferenceImageDescriptor
    var asset: ProjectArchiveAssetDescriptor
}

struct ProjectArchiveCanvasSnapshotEntry: Codable, Sendable, Equatable {
    var descriptor: PersistentCanvasSnapshotDescriptor
    var width: Int
    var height: Int
    var bytesPerRow: Int
    var pixelFormat: ProjectArchivePixelFormat
    var asset: ProjectArchiveAssetDescriptor
}

struct ProjectArchiveV2Manifest: Codable, Sendable, Equatable {
    static let formatIdentifier = "com.vladchen.artflex.project"
    static let currentFormatVersion = 2
    static let bakedGroupOpacityReaderVersion = 6
    static let independentSnapshotSizeReaderVersion = 7
    static let currentReaderVersion = independentSnapshotSizeReaderVersion
    static let manifestFilename = "manifest.json"
    static let projectStatePath = "project.json"
    static let previewPath = "preview.png"
    static let maximumPreviewByteCount = 16 * 1024 * 1024

    var formatIdentifier: String
    var formatVersion: Int
    var minimumReaderVersion: Int
    var savedAt: Date
    var projectState: ProjectArchiveAssetDescriptor
    var preview: ProjectArchiveAssetDescriptor?
    var retainedCrop: ProjectArchiveAssetDescriptor? = nil
    var editableSources: [ProjectArchiveAssetDescriptor] = []
    var layers: [ProjectArchiveLayerDescriptor]
    var referenceImages: [ProjectArchiveReferenceImageEntry]
    var savedSnapshots: [ProjectArchiveCanvasSnapshotEntry]

    enum CodingKeys: String, CodingKey {
        case formatIdentifier
        case formatVersion
        case minimumReaderVersion
        case savedAt
        case projectState
        case preview
        case retainedCrop
        case editableSources
        case layers
        case referenceImages
        case savedSnapshots
    }

    init(
        savedAt: Date,
        projectState: ProjectArchiveAssetDescriptor,
        preview: ProjectArchiveAssetDescriptor? = nil,
        layers: [ProjectArchiveLayerDescriptor],
        referenceImages: [ProjectArchiveReferenceImageEntry],
        savedSnapshots: [ProjectArchiveCanvasSnapshotEntry] = []
    ) {
        self.formatIdentifier = Self.formatIdentifier
        self.formatVersion = Self.currentFormatVersion
        self.minimumReaderVersion = 2
        self.savedAt = savedAt
        self.projectState = projectState
        self.preview = preview
        self.layers = layers
        self.referenceImages = referenceImages
        self.savedSnapshots = savedSnapshots
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        formatIdentifier = try container.decode(String.self, forKey: .formatIdentifier)
        formatVersion = try container.decode(Int.self, forKey: .formatVersion)
        minimumReaderVersion = try container.decode(Int.self, forKey: .minimumReaderVersion)
        savedAt = try container.decode(Date.self, forKey: .savedAt)
        projectState = try container.decode(ProjectArchiveAssetDescriptor.self, forKey: .projectState)
        preview = try container.decodeIfPresent(ProjectArchiveAssetDescriptor.self, forKey: .preview)
        retainedCrop = try container.decodeIfPresent(ProjectArchiveAssetDescriptor.self, forKey: .retainedCrop)
        editableSources = try container.decodeIfPresent([ProjectArchiveAssetDescriptor].self, forKey: .editableSources) ?? []
        layers = try container.decode([ProjectArchiveLayerDescriptor].self, forKey: .layers)
        referenceImages = try container.decodeIfPresent(
            [ProjectArchiveReferenceImageEntry].self,
            forKey: .referenceImages
        ) ?? []
        // Optional on purpose: V2 packages written before persistent snapshots remain readable.
        savedSnapshots = try container.decodeIfPresent(
            [ProjectArchiveCanvasSnapshotEntry].self,
            forKey: .savedSnapshots
        ) ?? []
    }
}


/// In-memory reuse never changes the archive format. Only compressed bytes are retained;
/// decoded full-canvas snapshots remain transient worker resources.
struct EncodedProjectLayerResource: Sendable, Equatable {
    var template: LayerHistorySnapshot
    var compressedPixels: Data
    var uncompressedByteCount: Int
    var sha256: String

    init(snapshot: LayerHistorySnapshot) throws {
        template = snapshot
        template.texture.pixelData = Data()
        compressedPixels = try ZlibCodec.compress(snapshot.texture.pixelData)
        uncompressedByteCount = snapshot.texture.pixelData.count
        sha256 = ProjectReferenceImageHash.sha256Hex(snapshot.texture.pixelData)
    }

    init(template: LayerHistorySnapshot, compressedPixels: Data, uncompressedByteCount: Int, sha256: String) {
        self.template = template; self.compressedPixels = compressedPixels
        self.uncompressedByteCount = uncompressedByteCount; self.sha256 = sha256
    }

    var key: LayerResourceKey { .init(layerID: template.layerID, kind: template.resourceKind) }

    func materialized() throws -> LayerHistorySnapshot {
        let data = try ZlibCodec.decompress(compressedPixels, expectedSize: uncompressedByteCount)
        guard ProjectReferenceImageHash.sha256Hex(data) == sha256 else {
            throw PersistenceError.invalidProject("图层缓存校验失败")
        }
        var snapshot = template
        snapshot.texture.pixelData = data
        return snapshot
    }
}


struct ProjectArchivePayload: Sendable, Equatable {
    var package: ProjectPackage
    var referenceImages: [ProjectReferenceImagePayload]
    var savedSnapshots: [PersistentCanvasSnapshotPayload]
    var previewPNGData: Data?
    var encodedLayerResources: [EncodedProjectLayerResource]
    var resourceReservation: WorkingResourceBudget.Reservation?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.package == rhs.package && lhs.referenceImages == rhs.referenceImages
            && lhs.savedSnapshots == rhs.savedSnapshots && lhs.previewPNGData == rhs.previewPNGData
            && lhs.encodedLayerResources == rhs.encodedLayerResources
    }

    init(
        package: ProjectPackage,
        referenceImages: [ProjectReferenceImagePayload] = [],
        savedSnapshots: [PersistentCanvasSnapshotPayload] = [],
        previewPNGData: Data? = nil,
        encodedLayerResources: [EncodedProjectLayerResource] = [],
        resourceReservation: WorkingResourceBudget.Reservation? = nil
    ) {
        self.package = package
        self.referenceImages = referenceImages
        self.savedSnapshots = savedSnapshots
        self.previewPNGData = previewPNGData
        self.encodedLayerResources = encodedLayerResources
        self.resourceReservation = resourceReservation
    }
}

/// Metadata-only view used to reject unsafe projects before any full-resolution pixel asset is
/// decompressed. The project state is small and contains no inline V2 layer pixels.
struct ProjectArchiveInspection: Sendable, Equatable {
    var workspace: WorkspaceState
    var layerResourceCount: Int
    var savedSnapshotByteCounts: [Int]
    var savedSnapshotCount: Int { savedSnapshotByteCounts.count }
    var referenceArchiveBytes: Int
    var estimatedReferenceResidentBytes: Int
    var totalUncompressedAssetBytes: Int
}

struct ProjectArchiveReadLimits: Sendable, Equatable {
    var maximumManifestBytes: Int
    var maximumProjectStateBytes: Int
    var maximumStoredAssetBytes: Int
    var maximumUncompressedAssetBytes: Int
    var maximumTotalUncompressedBytes: Int
    var maximumLayerCount: Int
    var maximumReferenceImageCount: Int
    var maximumSavedSnapshotCount: Int
    var maximumCanvasEdge: Int
    var maximumCanvasPixelCount: Int

    static let standard = ProjectArchiveReadLimits(
        maximumManifestBytes: 8 * 1024 * 1024,
        maximumProjectStateBytes: 64 * 1024 * 1024,
        maximumStoredAssetBytes: 512 * 1024 * 1024,
        maximumUncompressedAssetBytes: 512 * 1024 * 1024,
        maximumTotalUncompressedBytes: 2 * 1024 * 1024 * 1024,
        maximumLayerCount: 4_096,
        maximumReferenceImageCount: ProjectReferenceImageDescriptor.maximumSlotCount,
        maximumSavedSnapshotCount: 6,
        maximumCanvasEdge: CanvasCapacityPolicy.standard.maximumEdge,
        maximumCanvasPixelCount: CanvasCapacityPolicy.standard.maximumPixelCount
    )

    func supportsCanvasSize(_ size: CanvasSize) -> Bool {
        let (pixels, overflow) = size.width.multipliedReportingOverflow(by: size.height)
        return !overflow && size.width > 0 && size.height > 0
            && size.width <= maximumCanvasEdge && size.height <= maximumCanvasEdge
            && pixels <= maximumCanvasPixelCount
    }

    /// Keeps writer and reader limits symmetrical while scaling the total archive budget to the
    /// Metal device. Individual assets remain bounded so a malformed package cannot force one
    /// unreasonably large allocation during validation or open.
    static func adaptive(
        recommendedMaxWorkingSetSize: UInt64?,
        canvasCapacityPolicy: CanvasCapacityPolicy
    ) -> ProjectArchiveReadLimits {
        var limits = standard
        limits.maximumCanvasEdge = canvasCapacityPolicy.maximumEdge
        limits.maximumCanvasPixelCount = canvasCapacityPolicy.maximumPixelCount

        guard let recommendedMaxWorkingSetSize, recommendedMaxWorkingSetSize > 0 else {
            return limits
        }

        let gibibyte = UInt64(1024 * 1024 * 1024)
        let adaptiveTotal = min(
            16 * gibibyte,
            max(2 * gibibyte, recommendedMaxWorkingSetSize / 8)
        )
        limits.maximumTotalUncompressedBytes = Int(
            min(adaptiveTotal, UInt64(Int.max))
        )
        return limits
    }
}

enum ProjectArchiveV2Error: LocalizedError, Sendable, Equatable {
    case destinationExistsAsFile
    case archiveIsNotDirectory
    case missingManifest
    case manifestTooLarge(Int)
    case invalidFormatIdentifier(String)
    case unsupportedFormatVersion(Int)
    case unsupportedMinimumReaderVersion(Int)
    case invalidRelativePath(String)
    case symbolicLinkNotAllowed(String)
    case missingAsset(String)
    case assetIsNotRegularFile(String)
    case storedByteCountMismatch(path: String, expected: Int, actual: Int)
    case assetTooLarge(path: String, byteCount: Int)
    case totalAssetSizeTooLarge
    case insufficientDiskSpace(requiredBytes: Int64, availableBytes: Int64)
    case checksumMismatch(String)
    case duplicateLayerID(LayerID)
    case duplicateReferenceSlot(Int)
    case duplicateReferenceID(UUID)
    case duplicateSavedSnapshotID(UUID)
    case duplicatePixelResourceID(CanvasPixelResourceID)
    case duplicateAssetPath(String)
    case invalidLayerSnapshot(LayerID)
    case projectStateContainsInlineLayerSnapshots
    case projectLayerSetMismatch
    case invalidReferenceImage(String)
    case invalidSavedSnapshot(UUID)
    case malformedManifest(String)
    case malformedProjectState(String)
    case fileOperationFailed(String)

    var errorDescription: String? {
        switch self {
        case .destinationExistsAsFile:
            return "目标路径已存在且不是 ArtFlex 工程包目录"
        case .archiveIsNotDirectory:
            return "ArtFlex 工程包不是目录"
        case .missingManifest:
            return "ArtFlex 工程包缺少 manifest.json"
        case .manifestTooLarge(let byteCount):
            return "工程清单过大：\(byteCount) 字节"
        case .invalidFormatIdentifier(let identifier):
            return "工程格式标识无效：\(identifier)"
        case .unsupportedFormatVersion(let version):
            return "暂不支持工程格式版本 \(version)"
        case .unsupportedMinimumReaderVersion(let version):
            return "工程要求读取器版本 \(version) 或更高"
        case .invalidRelativePath(let path):
            return "工程包包含不安全的相对路径：\(path)"
        case .symbolicLinkNotAllowed(let path):
            return "工程包资产不允许使用符号链接：\(path)"
        case .missingAsset(let path):
            return "工程包缺少资产：\(path)"
        case .assetIsNotRegularFile(let path):
            return "工程包资产不是普通文件：\(path)"
        case .storedByteCountMismatch(let path, let expected, let actual):
            return "工程资产长度不匹配：\(path)，预期 \(expected)，实际 \(actual)"
        case .assetTooLarge(let path, let byteCount):
            return "工程资产超出读取上限：\(path)，\(byteCount) 字节"
        case .totalAssetSizeTooLarge:
            return "工程包解压后的总大小超出读取上限"
        case let .insufficientDiskSpace(requiredBytes, availableBytes):
            return "磁盘可用空间不足：保存至少需要 \(ByteCountFormatter.string(fromByteCount: requiredBytes, countStyle: .file))，当前可用 \(ByteCountFormatter.string(fromByteCount: availableBytes, countStyle: .file))"
        case .checksumMismatch(let path):
            return "工程资产校验失败：\(path)"
        case .duplicateLayerID(let layerID):
            return "工程包包含重复图层资产：\(layerID.rawValue.uuidString)"
        case .duplicateReferenceSlot(let slot):
            return "工程包包含重复参考图槽位：\(slot)"
        case .duplicateReferenceID(let id):
            return "工程包包含重复参考图记录：\(id.uuidString)"
        case .duplicateSavedSnapshotID(let id):
            return "工程包包含重复快照记录：\(id.uuidString)"
        case .duplicatePixelResourceID(let id):
            return "工程包包含重复快照像素资源：\(id.rawValue.uuidString)"
        case .duplicateAssetPath(let path):
            return "工程包路径被多个不同资产占用：\(path)"
        case .invalidLayerSnapshot(let layerID):
            return "图层像素数据无效：\(layerID.rawValue.uuidString)"
        case .projectStateContainsInlineLayerSnapshots:
            return "V2 工程状态不应内联图层像素数据"
        case .projectLayerSetMismatch:
            return "工程图层列表与图层资产不一致"
        case .invalidReferenceImage(let reason):
            return "参考图资产无效：\(reason)"
        case .invalidSavedSnapshot(let id):
            return "画布快照像素数据无效：\(id.uuidString)"
        case .malformedManifest(let reason):
            return "工程清单无法解析：\(reason)"
        case .malformedProjectState(let reason):
            return "工程状态无法解析：\(reason)"
        case .fileOperationFailed(let reason):
            return "工程包文件操作失败：\(reason)"
        }
    }
}

enum ProjectArchiveRelativePath {
    static func validate(_ relativePath: String) throws -> [String] {
        guard
            !relativePath.isEmpty,
            !relativePath.hasPrefix("/"),
            !relativePath.contains("\\"),
            !relativePath.contains("\0")
        else {
            throw ProjectArchiveV2Error.invalidRelativePath(relativePath)
        }

        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw ProjectArchiveV2Error.invalidRelativePath(relativePath)
        }
        return components
    }

    static func resolvedURL(
        in rootURL: URL,
        relativePath: String,
        fileManager: FileManager,
        requiresExistingFile: Bool
    ) throws -> URL {
        let components = try validate(relativePath)
        let standardizedRoot = rootURL.standardizedFileURL
        var candidate = standardizedRoot
        for component in components {
            candidate.appendPathComponent(component, isDirectory: false)
            if fileManager.fileExists(atPath: candidate.path),
               (try? candidate.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                throw ProjectArchiveV2Error.symbolicLinkNotAllowed(relativePath)
            }
        }

        let standardizedCandidate = candidate.standardizedFileURL
        guard pathComponents(of: standardizedCandidate, beginWith: standardizedRoot) else {
            throw ProjectArchiveV2Error.invalidRelativePath(relativePath)
        }

        if requiresExistingFile, !fileManager.fileExists(atPath: standardizedCandidate.path) {
            throw ProjectArchiveV2Error.missingAsset(relativePath)
        }
        return standardizedCandidate
    }

    private static func pathComponents(of candidate: URL, beginWith root: URL) -> Bool {
        let rootComponents = root.pathComponents
        let candidateComponents = candidate.pathComponents
        guard candidateComponents.count >= rootComponents.count else { return false }
        return zip(rootComponents, candidateComponents).allSatisfy(==)
    }
}

final class ProjectArchiveV2Writer {
    private let fileManager: FileManager
    private let limits: ProjectArchiveReadLimits
    private let availableCapacityProvider: (URL) -> Int64?

    init(
        fileManager: FileManager = .default,
        limits: ProjectArchiveReadLimits = .standard,
        availableCapacityProvider: @escaping (URL) -> Int64? = ProjectArchiveV2Writer.availableCapacity
    ) {
        self.fileManager = fileManager
        self.limits = limits
        self.availableCapacityProvider = availableCapacityProvider
    }

    @discardableResult
    func write(
        _ payload: ProjectArchivePayload,
        to destinationURL: URL,
        savedAt: Date = Date(),
        context: ProjectReadContext? = nil
    ) throws -> ProjectArchiveV2Manifest {
        try writePackage(payload, to: destinationURL, savedAt: savedAt, context: context, verifyBeforePublishing: true)
    }

    /// This fresh directory is intermediate input to the flat container.
    /// Its caller validates the extracted final archive before replacing a project.
    func writeFlatArchiveStagingPackage(
        _ payload: ProjectArchivePayload,
        to stagingURL: URL,
        context: ProjectReadContext?
    ) throws {
        _ = try writePackage(payload, to: stagingURL, savedAt: Date(), context: context, verifyBeforePublishing: false)
    }

    private func writePackage(
        _ payload: ProjectArchivePayload,
        to destinationURL: URL,
        savedAt: Date,
        context: ProjectReadContext?,
        verifyBeforePublishing: Bool
    ) throws -> ProjectArchiveV2Manifest {
        try context?.check()
        context?.report(.writing)
        var projectState = payload.package
        projectState.layerSnapshots = []
        let editableSources = try EditableProjectSources.collect(from: projectState.document)
        try projectState.document.mapEditableSourceAssets { asset in
            var reference = asset; try reference.installCompressed(nil); return reference
        }
        let retainedCrop = try projectState.document.cropRetention?.validated(for: projectState.document)
        let retainedCropData = try retainedCrop.map { try Self.makeEncoder().encode($0) }
        projectState.document.cropRetention = nil
        let projectData = try Self.makeEncoder().encode(projectState)
        let estimatedUncompressedBytes = try validate(
            payload,
            projectStateByteCount: projectData.count,
            retainedCropByteCount: retainedCropData?.count ?? 0
        )

        let parentURL = destinationURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: parentURL, withIntermediateDirectories: true)
        try validateAvailableCapacity(
            at: parentURL,
            estimatedUncompressedBytes: estimatedUncompressedBytes
        )

        var destinationIsDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: destinationURL.path, isDirectory: &destinationIsDirectory),
           !destinationIsDirectory.boolValue {
            throw ProjectArchiveV2Error.destinationExistsAsFile
        }

        let stagingURL = parentURL.appendingPathComponent(
            ".\(destinationURL.lastPathComponent).\(UUID().uuidString).tmp",
            isDirectory: true
        )
        try fileManager.createDirectory(at: stagingURL, withIntermediateDirectories: false)
        var stagingStillExists = true
        defer {
            if stagingStillExists {
                try? fileManager.removeItem(at: stagingURL)
            }
        }

        do {
            let projectAsset = makeAssetDescriptor(
                relativePath: ProjectArchiveV2Manifest.projectStatePath,
                compression: .none,
                storedData: projectData,
                uncompressedData: projectData
            )
            try write(projectData, descriptor: projectAsset, into: stagingURL)

            let previewAsset: ProjectArchiveAssetDescriptor?
            if let previewPNGData = payload.previewPNGData {
                let descriptor = makeAssetDescriptor(
                    relativePath: ProjectArchiveV2Manifest.previewPath,
                    compression: .none,
                    storedData: previewPNGData,
                    uncompressedData: previewPNGData
                )
                try write(previewPNGData, descriptor: descriptor, into: stagingURL)
                previewAsset = descriptor
            } else {
                previewAsset = nil
            }

            var layerDescriptors: [ProjectArchiveLayerDescriptor] = []
            layerDescriptors.reserveCapacity(payload.package.layerSnapshots.count)
            let encodedResources = Dictionary(uniqueKeysWithValues: payload.encodedLayerResources.map { ($0.key, $0) })
            for (index, layerSnapshot) in payload.package.layerSnapshots.enumerated() {
                try context?.check()
                context?.report(.writing, completed: index, total: payload.package.layerSnapshots.count)
                let pixelData = layerSnapshot.texture.pixelData
                let reused = encodedResources[.init(layerID: layerSnapshot.layerID, kind: layerSnapshot.resourceKind)]
                let compressedData = try reused?.compressedPixels ?? ZlibCodec.compress(pixelData)
                let resourceSuffix: String
                let pixelFormat: ProjectArchivePixelFormat
                switch layerSnapshot.resourceKind {
                case .content:
                    resourceSuffix = "content.bgra"
                    pixelFormat = layerSnapshot.texture.encoding == .premultipliedRGBA16FloatLinear ? .premultipliedRGBA16FloatLinear : .premultipliedBGRA8SRGB
                case .mask:
                    resourceSuffix = "mask.r8"
                    pixelFormat = .grayscale8Unorm
                }
                let relativePath = "layers/\(layerSnapshot.layerID.rawValue.uuidString.lowercased()).\(resourceSuffix).zlib"
                let asset = reused.map {
                    ProjectArchiveAssetDescriptor(relativePath: relativePath, compression: .zlib,
                        storedByteCount: compressedData.count, uncompressedByteCount: $0.uncompressedByteCount,
                        sha256: $0.sha256)
                } ?? makeAssetDescriptor(relativePath: relativePath, compression: .zlib,
                    storedData: compressedData, uncompressedData: pixelData)
                try write(compressedData, descriptor: asset, into: stagingURL)
                layerDescriptors.append(
                    ProjectArchiveLayerDescriptor(
                        layerID: layerSnapshot.layerID,
                        resourceKind: layerSnapshot.resourceKind,
                        originX: layerSnapshot.originX,
                        originY: layerSnapshot.originY,
                        width: layerSnapshot.texture.width,
                        height: layerSnapshot.texture.height,
                        bytesPerRow: layerSnapshot.texture.bytesPerRow,
                        pixelFormat: pixelFormat,
                        asset: asset
                    )
                )
            }

            var referenceEntries: [ProjectArchiveReferenceImageEntry] = []
            referenceEntries.reserveCapacity(payload.referenceImages.count)
            var writtenReferenceAssets: [ProjectReferenceImageAssetID: ProjectArchiveAssetDescriptor] = [:]
            for referenceImage in payload.referenceImages.sorted(by: {
                $0.descriptor.slotIndex < $1.descriptor.slotIndex
            }) {
                let asset: ProjectArchiveAssetDescriptor
                if let existing = writtenReferenceAssets[referenceImage.descriptor.assetID] {
                    asset = existing
                } else {
                    let relativePath = "assets/references/\(referenceImage.descriptor.assetID.rawValue).bin"
                    asset = makeAssetDescriptor(
                        relativePath: relativePath,
                        compression: .none,
                        storedData: referenceImage.encodedImageData,
                        uncompressedData: referenceImage.encodedImageData
                    )
                    try write(referenceImage.encodedImageData, descriptor: asset, into: stagingURL)
                    writtenReferenceAssets[referenceImage.descriptor.assetID] = asset
                }
                referenceEntries.append(
                    ProjectArchiveReferenceImageEntry(
                        descriptor: referenceImage.descriptor,
                        asset: asset
                    )
                )
            }

            var savedSnapshotEntries: [ProjectArchiveCanvasSnapshotEntry] = []
            savedSnapshotEntries.reserveCapacity(payload.savedSnapshots.count)
            for savedSnapshot in payload.savedSnapshots {
                try context?.check()
                let pixelData = savedSnapshot.pixels.pixelData
                let compressedData = try ZlibCodec.compress(pixelData)
                let resourceID = savedSnapshot.descriptor.pixelResourceID.rawValue.uuidString.lowercased()
                let relativePath = "snapshots/\(resourceID).bgra.zlib"
                let asset = makeAssetDescriptor(
                    relativePath: relativePath,
                    compression: .zlib,
                    storedData: compressedData,
                    uncompressedData: pixelData
                )
                try write(compressedData, descriptor: asset, into: stagingURL)
                savedSnapshotEntries.append(
                    ProjectArchiveCanvasSnapshotEntry(
                        descriptor: savedSnapshot.descriptor,
                        width: savedSnapshot.pixels.width,
                        height: savedSnapshot.pixels.height,
                        bytesPerRow: savedSnapshot.pixels.bytesPerRow,
                        pixelFormat: savedSnapshot.pixels.encoding == .premultipliedRGBA16FloatLinear ? .premultipliedRGBA16FloatLinear : .premultipliedBGRA8SRGB,
                        asset: asset
                    )
                )
            }

            var manifest = ProjectArchiveV2Manifest(
                savedAt: savedAt,
                projectState: projectAsset,
                preview: previewAsset,
                layers: layerDescriptors,
                referenceImages: referenceEntries,
                savedSnapshots: savedSnapshotEntries
            )
            if payload.package.document.colorStandard.pixelFormat == .rgba16Float || savedSnapshotEntries.contains(where: { $0.pixelFormat == .premultipliedRGBA16FloatLinear }) { manifest.minimumReaderVersion = 3 }
            if let retainedCropData {
                let compressed = try ZlibCodec.compress(retainedCropData)
                let asset = makeAssetDescriptor(relativePath: "retained-crop.json.zlib", compression: .zlib,
                    storedData: compressed, uncompressedData: retainedCropData)
                try write(compressed, descriptor: asset, into: stagingURL)
                manifest.retainedCrop = asset
                manifest.minimumReaderVersion = 3
            }
            for source in editableSources {
                try context?.check()
                guard let compressed = try source.compressedBytes() else { throw CocoaError(.fileReadCorruptFile) }
                let asset = ProjectArchiveAssetDescriptor(relativePath: EditableProjectSources.path(for: source.sha256),
                    compression: .zlib, storedByteCount: compressed.count, uncompressedByteCount: source.byteCount, sha256: source.sha256)
                try write(compressed, descriptor: asset, into: stagingURL)
                manifest.editableSources.append(asset)
            }
            if !editableSources.isEmpty { manifest.minimumReaderVersion = 4 }
            if payload.package.document.colorStandard.colorSpace == .extendedSRGB { manifest.minimumReaderVersion = 5 }
            if payload.package.document.hasBakedGroupOpacity {
                manifest.minimumReaderVersion = ProjectArchiveV2Manifest.bakedGroupOpacityReaderVersion
            }
            if savedSnapshotEntries.contains(where: { $0.descriptor.canvasSize != projectState.document.canvasSize }) {
                manifest.minimumReaderVersion = ProjectArchiveV2Manifest.independentSnapshotSizeReaderVersion
            }
            let manifestData = try Self.makeEncoder().encode(manifest)
            guard manifestData.count <= limits.maximumManifestBytes else {
                throw ProjectArchiveV2Error.manifestTooLarge(manifestData.count)
            }
            let manifestURL = stagingURL.appendingPathComponent(ProjectArchiveV2Manifest.manifestFilename)
            try manifestData.write(to: manifestURL, options: .atomic)

            if verifyBeforePublishing {
                // A directory package is the published artifact. Check its on-disk bytes.
                try ProjectArchiveV2Reader(fileManager: fileManager, limits: limits, context: context)
                    .validateArchive(at: stagingURL)
            }

            try context?.check()
            if verifyBeforePublishing && fileManager.fileExists(atPath: destinationURL.path) {
                _ = try fileManager.replaceItemAt(
                    destinationURL,
                    withItemAt: stagingURL,
                    backupItemName: nil,
                    options: []
                )
            } else {
                try fileManager.moveItem(at: stagingURL, to: destinationURL)
            }
            stagingStillExists = false
            return manifest
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ProjectArchiveV2Error {
            throw error
        } catch let error as ProjectReferenceImageError {
            throw ProjectArchiveV2Error.invalidReferenceImage(error.localizedDescription)
        } catch {
            throw ProjectArchiveV2Error.fileOperationFailed(error.localizedDescription)
        }
    }

    @discardableResult
    private func validate(
        _ payload: ProjectArchivePayload,
        projectStateByteCount: Int,
        retainedCropByteCount: Int = 0
    ) throws -> Int {
        guard projectStateByteCount <= limits.maximumProjectStateBytes else {
            throw ProjectArchiveV2Error.assetTooLarge(
                path: ProjectArchiveV2Manifest.projectStatePath,
                byteCount: projectStateByteCount
            )
        }
        var totalUncompressedBytes = 0
        func reserve(_ byteCount: Int, path: String) throws {
            guard byteCount >= 0, byteCount <= limits.maximumUncompressedAssetBytes else {
                throw ProjectArchiveV2Error.assetTooLarge(path: path, byteCount: byteCount)
            }
            let (sum, overflow) = totalUncompressedBytes.addingReportingOverflow(byteCount)
            guard !overflow, sum <= limits.maximumTotalUncompressedBytes else {
                throw ProjectArchiveV2Error.totalAssetSizeTooLarge
            }
            totalUncompressedBytes = sum
        }
        try reserve(projectStateByteCount, path: ProjectArchiveV2Manifest.projectStatePath)
        try reserve(retainedCropByteCount, path: "retained-crop.json.zlib")
        for source in try EditableProjectSources.collect(from: payload.package.document) {
            try reserve(source.byteCount, path: EditableProjectSources.path(for: source.sha256))
        }
        if let previewPNGData = payload.previewPNGData {
            guard previewPNGData.count <= ProjectArchiveV2Manifest.maximumPreviewByteCount else {
                throw ProjectArchiveV2Error.assetTooLarge(
                    path: ProjectArchiveV2Manifest.previewPath,
                    byteCount: previewPNGData.count
                )
            }
            try reserve(previewPNGData.count, path: ProjectArchiveV2Manifest.previewPath)
        }

        let layerSnapshots = payload.package.layerSnapshots
        guard layerSnapshots.count <= limits.maximumLayerCount else {
            throw ProjectArchiveV2Error.malformedManifest("图层数量超出保存上限")
        }
        let resourceKeys = layerSnapshots.map {
            ProjectArchiveLayerResourceKey(layerID: $0.layerID, resourceKind: $0.resourceKind)
        }
        guard Set(resourceKeys).count == resourceKeys.count else {
            let duplicate = resourceKeys.first { key in resourceKeys.filter { $0 == key }.count > 1 }!
            throw ProjectArchiveV2Error.duplicateLayerID(duplicate.layerID)
        }

        let expectedResourceKeys = Self.expectedLayerResourceKeys(in: payload.package.document)
        guard Set(resourceKeys) == expectedResourceKeys else {
            throw ProjectArchiveV2Error.projectLayerSetMismatch
        }

        let encodedKeys = payload.encodedLayerResources.map(\.key)
        guard Set(encodedKeys).count == encodedKeys.count else { throw ProjectArchiveV2Error.projectLayerSetMismatch }
        let encodedResources = Dictionary(uniqueKeysWithValues: payload.encodedLayerResources.map { ($0.key, $0) })
        let snapshotKeys = Set(layerSnapshots.map { LayerResourceKey(layerID: $0.layerID, kind: $0.resourceKind) })
        guard Set(encodedKeys).isSubset(of: snapshotKeys) else { throw ProjectArchiveV2Error.projectLayerSetMismatch }
        for layerSnapshot in layerSnapshots {
            let texture = layerSnapshot.texture
            let encoded = encodedResources[.init(layerID: layerSnapshot.layerID, kind: layerSnapshot.resourceKind)]
            if let encoded {
                guard encoded.template == layerSnapshot, texture.pixelData.isEmpty,
                      encoded.compressedPixels.count <= limits.maximumStoredAssetBytes else {
                    throw ProjectArchiveV2Error.invalidLayerSnapshot(layerSnapshot.layerID)
                }
            }
            let encoding: CanvasPixelEncoding = layerSnapshot.resourceKind == .mask ? .grayscale8 : payload.package.document.colorStandard.pixelFormat.encoding
            let bytesPerPixel = encoding.bytesPerPixel
            let (expectedBytesPerRow, rowOverflow) = texture.width.multipliedReportingOverflow(by: bytesPerPixel)
            let (expectedByteCount, countOverflow) = texture.bytesPerRow.multipliedReportingOverflow(by: texture.height)
            guard
                !rowOverflow,
                !countOverflow,
                layerSnapshot.originX >= 0,
                layerSnapshot.originY >= 0,
                texture.width > 0,
                texture.height > 0,
                texture.encoding == encoding,
                texture.bytesPerRow == expectedBytesPerRow,
                (encoded?.uncompressedByteCount ?? texture.pixelData.count) == expectedByteCount
            else {
                throw ProjectArchiveV2Error.invalidLayerSnapshot(layerSnapshot.layerID)
            }
            try reserve(
                expectedByteCount,
                path: "图层 \(layerSnapshot.layerID.rawValue.uuidString)"
            )
        }

        var slots = Set<Int>()
        var recordIDs = Set<UUID>()
        guard payload.referenceImages.count <= limits.maximumReferenceImageCount else {
            throw ProjectArchiveV2Error.malformedManifest("参考图数量超出保存上限")
        }
        var reservedReferenceAssetIDs = Set<ProjectReferenceImageAssetID>()
        for referenceImage in payload.referenceImages {
            do {
                try referenceImage.validate()
            } catch {
                throw ProjectArchiveV2Error.invalidReferenceImage(error.localizedDescription)
            }
            guard slots.insert(referenceImage.descriptor.slotIndex).inserted else {
                throw ProjectArchiveV2Error.duplicateReferenceSlot(referenceImage.descriptor.slotIndex)
            }
            guard recordIDs.insert(referenceImage.descriptor.id).inserted else {
                throw ProjectArchiveV2Error.duplicateReferenceID(referenceImage.descriptor.id)
            }
            if reservedReferenceAssetIDs.insert(referenceImage.descriptor.assetID).inserted {
                try reserve(
                    referenceImage.encodedImageData.count,
                    path: "参考图 \(referenceImage.descriptor.originalFilename)"
                )
            }
        }

        guard payload.savedSnapshots.count <= limits.maximumSavedSnapshotCount else {
            throw ProjectArchiveV2Error.malformedManifest("画布快照数量超出上限")
        }
        var snapshotIDs = Set<UUID>()
        var pixelResourceIDs = Set<CanvasPixelResourceID>()
        for savedSnapshot in payload.savedSnapshots {
            let descriptor = savedSnapshot.descriptor
            let (expectedBytesPerRow, rowOverflow) = descriptor.canvasSize.width
                .multipliedReportingOverflow(by: savedSnapshot.pixels.encoding.bytesPerPixel)
            let (expectedByteCount, countOverflow) = expectedBytesPerRow
                .multipliedReportingOverflow(by: descriptor.canvasSize.height)
            guard snapshotIDs.insert(descriptor.id).inserted else {
                throw ProjectArchiveV2Error.duplicateSavedSnapshotID(descriptor.id)
            }
            guard pixelResourceIDs.insert(descriptor.pixelResourceID).inserted else {
                throw ProjectArchiveV2Error.duplicatePixelResourceID(descriptor.pixelResourceID)
            }
            guard
                descriptor.kind == .flattenedCanvas,
                descriptor.thumbnailResourceID == nil,
                limits.supportsCanvasSize(descriptor.canvasSize),
                savedSnapshot.pixels.encoding != .grayscale8,
                !rowOverflow,
                !countOverflow,
                savedSnapshot.pixels.width == descriptor.canvasSize.width,
                savedSnapshot.pixels.height == descriptor.canvasSize.height,
                savedSnapshot.pixels.bytesPerRow == expectedBytesPerRow,
                savedSnapshot.pixels.pixelData.count == expectedByteCount
            else {
                throw ProjectArchiveV2Error.invalidSavedSnapshot(descriptor.id)
            }
            try reserve(
                savedSnapshot.pixels.pixelData.count,
                path: "画布快照 \(descriptor.id.uuidString)"
            )
        }
        return totalUncompressedBytes
    }

    private func validateAvailableCapacity(
        at parentURL: URL,
        estimatedUncompressedBytes: Int
    ) throws {
        guard let availableBytes = availableCapacityProvider(parentURL), availableBytes >= 0 else {
            return
        }
        let safetyMargin = Int64(64 * 1024 * 1024)
        let estimated = Int64(clamping: estimatedUncompressedBytes)
        let (requiredBytes, overflow) = estimated.addingReportingOverflow(safetyMargin)
        guard !overflow, availableBytes >= requiredBytes else {
            throw ProjectArchiveV2Error.insufficientDiskSpace(
                requiredBytes: overflow ? Int64.max : requiredBytes,
                availableBytes: availableBytes
            )
        }
    }

    private static func availableCapacity(at url: URL) -> Int64? {
        try? url.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]
        ).volumeAvailableCapacityForImportantUsage
    }

    private static func expectedLayerResourceKeys(in document: ArtDocument) -> Set<ProjectArchiveLayerResourceKey> {
        var keys = Set(document.paintLayers.map {
            ProjectArchiveLayerResourceKey(layerID: $0.id, resourceKind: .content)
        })
        for layer in document.paintLayers where layer.mask != nil {
            keys.insert(ProjectArchiveLayerResourceKey(layerID: layer.id, resourceKind: .mask))
        }
        return keys
    }

    private func makeAssetDescriptor(
        relativePath: String,
        compression: ProjectArchiveCompression,
        storedData: Data,
        uncompressedData: Data
    ) -> ProjectArchiveAssetDescriptor {
        ProjectArchiveAssetDescriptor(
            relativePath: relativePath,
            compression: compression,
            storedByteCount: storedData.count,
            uncompressedByteCount: uncompressedData.count,
            sha256: ProjectReferenceImageHash.sha256Hex(uncompressedData)
        )
    }

    private func write(
        _ data: Data,
        descriptor: ProjectArchiveAssetDescriptor,
        into rootURL: URL
    ) throws {
        let destination = try ProjectArchiveRelativePath.resolvedURL(
            in: rootURL,
            relativePath: descriptor.relativePath,
            fileManager: fileManager,
            requiresExistingFile: false
        )
        try fileManager.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: destination, options: .atomic)
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

final class ProjectArchiveV2Reader {
    private let fileManager: FileManager
    private let limits: ProjectArchiveReadLimits
    private let context: ProjectReadContext?

    init(
        fileManager: FileManager = .default,
        limits: ProjectArchiveReadLimits = .standard,
        context: ProjectReadContext? = nil
    ) {
        self.fileManager = fileManager
        self.limits = limits
        self.context = context
    }

    /// Reads only the bounded, hash-validated preview asset, never layer pixels.
    func previewData(from archiveURL: URL) throws -> Data? {
        let manifest = try loadManifest(from: archiveURL)
        guard let preview = manifest.preview else { return nil }
        return try readAsset(preview, from: archiveURL,
            maximumUncompressedBytes: ProjectArchiveV2Manifest.maximumPreviewByteCount)
    }

    func inspect(from archiveURL: URL) throws -> ProjectArchiveInspection {
        try context?.check()
        context?.report(.inspecting)
        let manifest = try loadManifest(from: archiveURL)
        var totalUncompressedBytes = 0
        func reserve(_ descriptor: ProjectArchiveAssetDescriptor) throws {
            guard descriptor.storedByteCount <= limits.maximumStoredAssetBytes,
                  descriptor.uncompressedByteCount <= limits.maximumUncompressedAssetBytes else {
                throw ProjectArchiveV2Error.assetTooLarge(
                    path: descriptor.relativePath,
                    byteCount: max(descriptor.storedByteCount, descriptor.uncompressedByteCount)
                )
            }
            let (sum, overflow) = totalUncompressedBytes.addingReportingOverflow(
                descriptor.uncompressedByteCount
            )
            guard !overflow, sum <= limits.maximumTotalUncompressedBytes else {
                throw ProjectArchiveV2Error.totalAssetSizeTooLarge
            }
            totalUncompressedBytes = sum
        }

        try reserve(manifest.projectState)
        if let retainedCrop = manifest.retainedCrop { try reserve(retainedCrop) }
        for source in manifest.editableSources { try reserve(source) }
        if let preview = manifest.preview {
            guard preview.uncompressedByteCount <= ProjectArchiveV2Manifest.maximumPreviewByteCount else {
                throw ProjectArchiveV2Error.assetTooLarge(
                    path: preview.relativePath,
                    byteCount: preview.uncompressedByteCount
                )
            }
            try reserve(preview)
        }
        let projectData = try readAsset(
            manifest.projectState,
            from: archiveURL,
            maximumUncompressedBytes: limits.maximumProjectStateBytes
        )
        var package: ProjectPackage
        do {
            package = try Self.makeDecoder().decode(ProjectPackage.self, from: projectData)
        } catch {
            throw ProjectArchiveV2Error.malformedProjectState(error.localizedDescription)
        }
        guard package.layerSnapshots.isEmpty else {
            throw ProjectArchiveV2Error.projectStateContainsInlineLayerSnapshots
        }
        try validateCanvasSize(package.document.canvasSize)
        try loadRetainedCrop(into: &package, manifest: manifest, from: archiveURL)
        try loadEditableSources(into: &package, manifest: manifest, from: archiveURL, verifyBytes: false, hydrate: false)

        for layer in manifest.layers {
            try validate(layer, canvasSize: package.document.canvasSize, encoding: package.document.colorStandard.pixelFormat.encoding)
            try reserve(layer.asset)
        }
        let expectedResourceKeys = Self.expectedLayerResourceKeys(in: package.document)
        let actualResourceKeys = Set(manifest.layers.map {
            ProjectArchiveLayerResourceKey(layerID: $0.layerID, resourceKind: $0.resourceKind)
        })
        guard actualResourceKeys == expectedResourceKeys else {
            throw ProjectArchiveV2Error.projectLayerSetMismatch
        }

        var referenceArchiveBytes = 0
        var estimatedReferenceResidentBytes = 0
        var reservedReferencePaths = Set<String>()
        for entry in manifest.referenceImages {
            if reservedReferencePaths.insert(entry.asset.relativePath).inserted {
                try reserve(entry.asset)
                referenceArchiveBytes = Self.saturatingAdd(
                    referenceArchiveBytes,
                    entry.asset.uncompressedByteCount
                )
            }
            let decodedBytes = Self.estimatedReferenceDecodedBytes(
                width: entry.descriptor.pixelWidth,
                height: entry.descriptor.pixelHeight,
                maximumDimension: 768
            )
            estimatedReferenceResidentBytes = Self.saturatingAdd(
                estimatedReferenceResidentBytes,
                Self.saturatingAdd(entry.asset.uncompressedByteCount, decodedBytes)
            )
        }

        for entry in manifest.savedSnapshots {
            try validate(entry, canvasSize: package.document.canvasSize, readerVersion: manifest.minimumReaderVersion)
            try reserve(entry.asset)
        }

        var workspace = package.workspaceState
        workspace.document.normalizeLayerHierarchy()
        return ProjectArchiveInspection(
            workspace: workspace,
            layerResourceCount: manifest.layers.count,
            savedSnapshotByteCounts: manifest.savedSnapshots.map(\.asset.uncompressedByteCount),
            referenceArchiveBytes: referenceArchiveBytes,
            estimatedReferenceResidentBytes: estimatedReferenceResidentBytes,
            totalUncompressedAssetBytes: totalUncompressedBytes
        )
    }

    /// Performs a complete integrity pass without retaining decoded layer and snapshot pixels.
    /// The writer uses this against its staging directory before replacing the last good project.
    func validateArchive(at archiveURL: URL) throws {
        let manifest = try loadManifest(from: archiveURL)
        var totalUncompressedBytes = 0
        func reserveUncompressedBytes(_ count: Int) throws {
            let (sum, overflow) = totalUncompressedBytes.addingReportingOverflow(count)
            guard !overflow, sum <= limits.maximumTotalUncompressedBytes else {
                throw ProjectArchiveV2Error.totalAssetSizeTooLarge
            }
            totalUncompressedBytes = sum
        }

        try reserveUncompressedBytes(manifest.projectState.uncompressedByteCount)
        if let retainedCrop = manifest.retainedCrop { try reserveUncompressedBytes(retainedCrop.uncompressedByteCount) }
        for source in manifest.editableSources { try reserveUncompressedBytes(source.uncompressedByteCount) }
        if let preview = manifest.preview {
            guard preview.uncompressedByteCount <= ProjectArchiveV2Manifest.maximumPreviewByteCount else {
                throw ProjectArchiveV2Error.assetTooLarge(
                    path: preview.relativePath,
                    byteCount: preview.uncompressedByteCount
                )
            }
            try reserveUncompressedBytes(preview.uncompressedByteCount)
            _ = try readAsset(
                preview,
                from: archiveURL,
                maximumUncompressedBytes: ProjectArchiveV2Manifest.maximumPreviewByteCount
            )
        }
        let projectData = try readAsset(
            manifest.projectState,
            from: archiveURL,
            maximumUncompressedBytes: limits.maximumProjectStateBytes
        )
        var package: ProjectPackage
        do {
            package = try Self.makeDecoder().decode(ProjectPackage.self, from: projectData)
        } catch {
            throw ProjectArchiveV2Error.malformedProjectState(error.localizedDescription)
        }
        guard package.layerSnapshots.isEmpty else {
            throw ProjectArchiveV2Error.projectStateContainsInlineLayerSnapshots
        }
        try validateCanvasSize(package.document.canvasSize)
        try loadRetainedCrop(into: &package, manifest: manifest, from: archiveURL)
        try loadEditableSources(into: &package, manifest: manifest, from: archiveURL, verifyBytes: true, hydrate: false)

        for layer in manifest.layers {
            try validate(layer, canvasSize: package.document.canvasSize, encoding: package.document.colorStandard.pixelFormat.encoding)
            try reserveUncompressedBytes(layer.asset.uncompressedByteCount)
            _ = try readAsset(
                layer.asset,
                from: archiveURL,
                maximumUncompressedBytes: limits.maximumUncompressedAssetBytes
            )
        }
        let expectedResourceKeys = Self.expectedLayerResourceKeys(in: package.document)
        let decodedResourceKeys = Set(manifest.layers.map {
            ProjectArchiveLayerResourceKey(layerID: $0.layerID, resourceKind: $0.resourceKind)
        })
        guard decodedResourceKeys == expectedResourceKeys else {
            throw ProjectArchiveV2Error.projectLayerSetMismatch
        }

        var validatedReferencePaths = Set<String>()
        for entry in manifest.referenceImages {
            guard validatedReferencePaths.insert(entry.asset.relativePath).inserted else { continue }
            try reserveUncompressedBytes(entry.asset.uncompressedByteCount)
            let data = try readAsset(
                entry.asset,
                from: archiveURL,
                maximumUncompressedBytes: limits.maximumUncompressedAssetBytes
            )
            do {
                _ = try ProjectReferenceImagePayload(
                    descriptor: entry.descriptor,
                    encodedImageData: data
                )
            } catch {
                throw ProjectArchiveV2Error.invalidReferenceImage(error.localizedDescription)
            }
        }

        for entry in manifest.savedSnapshots {
            try validate(entry, canvasSize: package.document.canvasSize, readerVersion: manifest.minimumReaderVersion)
            try reserveUncompressedBytes(entry.asset.uncompressedByteCount)
            _ = try readAsset(
                entry.asset,
                from: archiveURL,
                maximumUncompressedBytes: limits.maximumUncompressedAssetBytes
            )
        }
    }

    func read(from archiveURL: URL,
              consumeLayer: ((LayerHistorySnapshot, CanvasSize) throws -> Void)? = nil) throws -> ProjectArchivePayload {
        try context?.check()
        let manifest = try loadManifest(from: archiveURL)

        var totalUncompressedBytes = 0
        func reserveUncompressedBytes(_ count: Int) throws {
            let (sum, overflow) = totalUncompressedBytes.addingReportingOverflow(count)
            guard !overflow, sum <= limits.maximumTotalUncompressedBytes else {
                throw ProjectArchiveV2Error.totalAssetSizeTooLarge
            }
            totalUncompressedBytes = sum
        }

        try reserveUncompressedBytes(manifest.projectState.uncompressedByteCount)
        if let retainedCrop = manifest.retainedCrop { try reserveUncompressedBytes(retainedCrop.uncompressedByteCount) }
        for source in manifest.editableSources { try reserveUncompressedBytes(source.uncompressedByteCount) }
        let previewPNGData: Data?
        if let preview = manifest.preview {
            guard preview.uncompressedByteCount <= ProjectArchiveV2Manifest.maximumPreviewByteCount else {
                throw ProjectArchiveV2Error.assetTooLarge(
                    path: preview.relativePath,
                    byteCount: preview.uncompressedByteCount
                )
            }
            try reserveUncompressedBytes(preview.uncompressedByteCount)
            previewPNGData = try readAsset(
                preview,
                from: archiveURL,
                maximumUncompressedBytes: ProjectArchiveV2Manifest.maximumPreviewByteCount
            )
        } else {
            previewPNGData = nil
        }
        context?.preview(previewPNGData)
        let projectData = try readAsset(
            manifest.projectState,
            from: archiveURL,
            maximumUncompressedBytes: limits.maximumProjectStateBytes
        )
        var package: ProjectPackage
        do {
            package = try Self.makeDecoder().decode(ProjectPackage.self, from: projectData)
        } catch {
            throw ProjectArchiveV2Error.malformedProjectState(error.localizedDescription)
        }
        guard package.layerSnapshots.isEmpty else {
            throw ProjectArchiveV2Error.projectStateContainsInlineLayerSnapshots
        }
        try validateCanvasSize(package.document.canvasSize)
        try loadRetainedCrop(into: &package, manifest: manifest, from: archiveURL)
        try loadEditableSources(into: &package, manifest: manifest, from: archiveURL, verifyBytes: true, hydrate: true)

        var layerSnapshots: [LayerHistorySnapshot] = []
        layerSnapshots.reserveCapacity(manifest.layers.count)
        for (index, layer) in manifest.layers.enumerated() {
            try context?.check()
            context?.report(.layers, completed: index, total: manifest.layers.count)
            try validate(layer, canvasSize: package.document.canvasSize, encoding: package.document.colorStandard.pixelFormat.encoding)
            try reserveUncompressedBytes(layer.asset.uncompressedByteCount)
            let pixelData = try readAsset(
                layer.asset,
                from: archiveURL,
                maximumUncompressedBytes: limits.maximumUncompressedAssetBytes
            )
            var snapshot = LayerHistorySnapshot(
                    layerID: layer.layerID,
                    resourceKind: layer.resourceKind,
                    texture: LayerTextureSnapshot(
                        width: layer.width,
                        height: layer.height,
                        bytesPerRow: layer.bytesPerRow,
                        pixelData: pixelData, encoding: layer.pixelFormat.encoding
                    ),
                    originX: layer.originX,
                    originY: layer.originY
                )
            if let consumeLayer {
                try consumeLayer(snapshot, package.document.canvasSize)
                snapshot.texture.pixelData = Data()
            }
            layerSnapshots.append(snapshot)
            context?.report(.layers, completed: index + 1, total: manifest.layers.count)
        }
        let expectedResourceKeys = Self.expectedLayerResourceKeys(in: package.document)
        let decodedResourceKeys = Set(layerSnapshots.map {
            ProjectArchiveLayerResourceKey(layerID: $0.layerID, resourceKind: $0.resourceKind)
        })
        guard decodedResourceKeys == expectedResourceKeys else {
            throw ProjectArchiveV2Error.projectLayerSetMismatch
        }
        package.layerSnapshots = layerSnapshots

        var decodedAssetCache: [String: Data] = [:]
        var referenceImages: [ProjectReferenceImagePayload] = []
        referenceImages.reserveCapacity(manifest.referenceImages.count)
        for (index, entry) in manifest.referenceImages.sorted(by: {
            $0.descriptor.slotIndex < $1.descriptor.slotIndex
        }).enumerated() {
            try context?.check()
            context?.report(.references, completed: index, total: manifest.referenceImages.count + manifest.savedSnapshots.count)
            let data: Data
            if let cached = decodedAssetCache[entry.asset.relativePath] {
                data = cached
            } else {
                try reserveUncompressedBytes(entry.asset.uncompressedByteCount)
                data = try readAsset(
                    entry.asset,
                    from: archiveURL,
                    maximumUncompressedBytes: limits.maximumUncompressedAssetBytes
                )
                decodedAssetCache[entry.asset.relativePath] = data
            }
            do {
                referenceImages.append(
                    try ProjectReferenceImagePayload(
                        descriptor: entry.descriptor,
                        encodedImageData: data
                    )
                )
            } catch {
                throw ProjectArchiveV2Error.invalidReferenceImage(error.localizedDescription)
            }
        }

        var savedSnapshots: [PersistentCanvasSnapshotPayload] = []
        savedSnapshots.reserveCapacity(manifest.savedSnapshots.count)
        for (index, entry) in manifest.savedSnapshots.enumerated() {
            try context?.check()
            context?.report(.references, completed: manifest.referenceImages.count + index, total: manifest.referenceImages.count + manifest.savedSnapshots.count)
            try validate(entry, canvasSize: package.document.canvasSize, readerVersion: manifest.minimumReaderVersion)
            try reserveUncompressedBytes(entry.asset.uncompressedByteCount)
            let pixelData = try readAsset(
                entry.asset,
                from: archiveURL,
                maximumUncompressedBytes: limits.maximumUncompressedAssetBytes
            )
            savedSnapshots.append(
                PersistentCanvasSnapshotPayload(
                    descriptor: entry.descriptor,
                    pixels: LayerTextureSnapshot(
                        width: entry.width,
                        height: entry.height,
                        bytesPerRow: entry.bytesPerRow,
                        pixelData: pixelData, encoding: entry.pixelFormat.encoding
                    )
                )
            )
        }

        return ProjectArchivePayload(
            package: package,
            referenceImages: referenceImages,
            savedSnapshots: savedSnapshots,
            previewPNGData: previewPNGData
        )
    }

    private func loadManifest(from archiveURL: URL) throws -> ProjectArchiveV2Manifest {
        var archiveIsDirectory: ObjCBool = false
        guard
            fileManager.fileExists(atPath: archiveURL.path, isDirectory: &archiveIsDirectory),
            archiveIsDirectory.boolValue
        else {
            throw ProjectArchiveV2Error.archiveIsNotDirectory
        }

        let manifestURL = archiveURL.appendingPathComponent(ProjectArchiveV2Manifest.manifestFilename)
        guard fileManager.fileExists(atPath: manifestURL.path) else {
            throw ProjectArchiveV2Error.missingManifest
        }
        let manifestSize = try fileByteCount(at: manifestURL)
        guard manifestSize <= limits.maximumManifestBytes else {
            throw ProjectArchiveV2Error.manifestTooLarge(manifestSize)
        }

        let manifest: ProjectArchiveV2Manifest
        do {
            manifest = try Self.makeDecoder().decode(
                ProjectArchiveV2Manifest.self,
                from: Data(contentsOf: manifestURL)
            )
        } catch {
            throw ProjectArchiveV2Error.malformedManifest(error.localizedDescription)
        }
        try validateManifestHeader(manifest)
        try validateManifestCollections(manifest)
        return manifest
    }

    private func validateManifestHeader(_ manifest: ProjectArchiveV2Manifest) throws {
        guard manifest.formatIdentifier == ProjectArchiveV2Manifest.formatIdentifier else {
            throw ProjectArchiveV2Error.invalidFormatIdentifier(manifest.formatIdentifier)
        }
        guard manifest.minimumReaderVersion <= ProjectArchiveV2Manifest.currentReaderVersion else {
            throw ProjectArchiveV2Error.unsupportedMinimumReaderVersion(manifest.minimumReaderVersion)
        }
        guard manifest.formatVersion == ProjectArchiveV2Manifest.currentFormatVersion else {
            throw ProjectArchiveV2Error.unsupportedFormatVersion(manifest.formatVersion)
        }
    }

    private func validateManifestCollections(_ manifest: ProjectArchiveV2Manifest) throws {
        guard manifest.layers.count <= limits.maximumLayerCount else {
            throw ProjectArchiveV2Error.malformedManifest("图层数量超出读取上限")
        }
        guard manifest.referenceImages.count <= limits.maximumReferenceImageCount else {
            throw ProjectArchiveV2Error.malformedManifest("参考图数量超出读取上限")
        }
        guard manifest.savedSnapshots.count <= limits.maximumSavedSnapshotCount else {
            throw ProjectArchiveV2Error.malformedManifest("画布快照数量超出读取上限")
        }

        var layerResources = Set<ProjectArchiveLayerResourceKey>()
        var referenceSlots = Set<Int>()
        var referenceIDs = Set<UUID>()
        var savedSnapshotIDs = Set<UUID>()
        var pixelResourceIDs = Set<CanvasPixelResourceID>()
        var descriptorByPath: [String: ProjectArchiveAssetDescriptor] = [:]

        func validateAsset(_ asset: ProjectArchiveAssetDescriptor) throws {
            _ = try ProjectArchiveRelativePath.validate(asset.relativePath)
            guard asset.storedByteCount >= 0, asset.uncompressedByteCount >= 0 else {
                throw ProjectArchiveV2Error.malformedManifest("资产长度不能为负数")
            }
            if let existing = descriptorByPath[asset.relativePath], existing != asset {
                throw ProjectArchiveV2Error.duplicateAssetPath(asset.relativePath)
            }
            descriptorByPath[asset.relativePath] = asset
        }

        guard manifest.editableSources.count <= limits.maximumLayerCount * 2 + 8 else {
            throw ProjectArchiveV2Error.malformedManifest("可编辑源素材数量超出上限")
        }
        var sourceHashes = Set<String>()
        for source in manifest.editableSources {
            guard manifest.minimumReaderVersion >= 4, source.sha256.count == 64,
                  source.sha256.allSatisfy({ $0.isHexDigit }), sourceHashes.insert(source.sha256).inserted,
                  source.relativePath == EditableProjectSources.path(for: source.sha256), source.compression == .zlib else {
                throw ProjectArchiveV2Error.malformedManifest("可编辑源素材标识或版本无效")
            }
            try validateAsset(source)
        }
        try validateAsset(manifest.projectState)
        if let retainedCrop = manifest.retainedCrop {
            guard retainedCrop.relativePath == "retained-crop.json.zlib", manifest.minimumReaderVersion >= 3 else {
                throw ProjectArchiveV2Error.malformedManifest("保留裁剪资源路径或版本无效")
            }
            try validateAsset(retainedCrop)
        }
        if let preview = manifest.preview {
            guard preview.relativePath == ProjectArchiveV2Manifest.previewPath else {
                throw ProjectArchiveV2Error.invalidRelativePath(preview.relativePath)
            }
            try validateAsset(preview)
        }
        for layer in manifest.layers {
            let resourceKey = ProjectArchiveLayerResourceKey(
                layerID: layer.layerID,
                resourceKind: layer.resourceKind
            )
            guard layerResources.insert(resourceKey).inserted else {
                throw ProjectArchiveV2Error.duplicateLayerID(layer.layerID)
            }
            try validateAsset(layer.asset)
        }
        for entry in manifest.referenceImages {
            do {
                try entry.descriptor.validate()
            } catch {
                throw ProjectArchiveV2Error.invalidReferenceImage(error.localizedDescription)
            }
            guard referenceSlots.insert(entry.descriptor.slotIndex).inserted else {
                throw ProjectArchiveV2Error.duplicateReferenceSlot(entry.descriptor.slotIndex)
            }
            guard referenceIDs.insert(entry.descriptor.id).inserted else {
                throw ProjectArchiveV2Error.duplicateReferenceID(entry.descriptor.id)
            }
            try validateAsset(entry.asset)
        }
        for entry in manifest.savedSnapshots {
            guard savedSnapshotIDs.insert(entry.descriptor.id).inserted else {
                throw ProjectArchiveV2Error.duplicateSavedSnapshotID(entry.descriptor.id)
            }
            guard pixelResourceIDs.insert(entry.descriptor.pixelResourceID).inserted else {
                throw ProjectArchiveV2Error.duplicatePixelResourceID(entry.descriptor.pixelResourceID)
            }
            try validateAsset(entry.asset)
        }
    }

    private func loadEditableSources(into package: inout ProjectPackage, manifest: ProjectArchiveV2Manifest,
                                     from url: URL, verifyBytes: Bool, hydrate: Bool) throws {
        let descriptors = Dictionary(uniqueKeysWithValues: manifest.editableSources.map { ($0.sha256, $0) })
        let expected = Set(package.document.editableSourceAssets.map(\.sha256))
        guard expected == Set(descriptors.keys) else { throw ProjectArchiveV2Error.malformedProjectState("可编辑源素材不完整") }
        var hydratedByHash: [String: EditableSourceAsset] = [:]
        if verifyBytes {
            for (index, asset) in manifest.editableSources.enumerated() {
                try context?.check()
                context?.report(.sources, completed: index, total: manifest.editableSources.count)
                let data = try readAsset(asset, from: url, maximumUncompressedBytes: limits.maximumUncompressedAssetBytes)
                if hydrate { hydratedByHash[asset.sha256] = try EditableSourceAsset(data: data) }
            }
        }
        try package.document.mapEditableSourceAssets { source in
            guard !source.hasPayload, let descriptor = descriptors[source.sha256],
                  descriptor.uncompressedByteCount == source.byteCount else {
                throw ProjectArchiveV2Error.malformedProjectState("可编辑源素材长度或存储方式无效")
            }
            return hydratedByHash[source.sha256] ?? source
        }
        for layer in package.document.layers { try layer.editableContent?.validate() }
        guard (package.document.storedBranches?.count ?? 0) <= 8,
              Set((package.document.storedBranches ?? []).map(\.id)).count == (package.document.storedBranches?.count ?? 0) else {
            throw ProjectArchiveV2Error.malformedProjectState("保存方案数量或标识无效")
        }
        for branch in package.document.storedBranches ?? [] { try branch.validate() }
    }

    private func loadRetainedCrop(into package: inout ProjectPackage, manifest: ProjectArchiveV2Manifest, from url: URL) throws {
        if let asset = manifest.retainedCrop {
            guard package.document.cropRetention == nil else { throw ProjectArchiveV2Error.malformedProjectState("重复的裁剪保留数据") }
            let data = try readAsset(asset, from: url, maximumUncompressedBytes: limits.maximumUncompressedAssetBytes)
            package.document.cropRetention = try Self.makeDecoder().decode(CanvasCropRetention.self, from: data)
        }
        if let retention = package.document.cropRetention {
            _ = try retention.validated(for: package.document)
            var decodedPixelBytes = 0
            for tile in retention.tiles {
                let bytes = tile.region.width * tile.region.height * tile.encoding.bytesPerPixel
                let (total, overflow) = decodedPixelBytes.addingReportingOverflow(bytes)
                guard !overflow, total <= limits.maximumTotalUncompressedBytes else { throw ProjectArchiveV2Error.totalAssetSizeTooLarge }
                decodedPixelBytes = total
                _ = try NonDestructiveCanvasCrop.decode(tile)
            }
        }
    }

    private func validateCanvasSize(_ canvasSize: CanvasSize) throws {
        guard limits.supportsCanvasSize(canvasSize) else {
            throw ProjectArchiveV2Error.malformedProjectState("画布尺寸超出读取上限")
        }
    }

    private func validate(
        _ layer: ProjectArchiveLayerDescriptor,
        canvasSize: CanvasSize, encoding: CanvasPixelEncoding
    ) throws {
        let expectedEncoding: CanvasPixelEncoding = layer.resourceKind == .mask ? .grayscale8 : encoding
        let bytesPerPixel = expectedEncoding.bytesPerPixel
        let (expectedBytesPerRow, rowOverflow) = layer.width.multipliedReportingOverflow(by: bytesPerPixel)
        let (expectedByteCount, countOverflow) = layer.bytesPerRow.multipliedReportingOverflow(by: layer.height)
        let (maxX, xOverflow) = layer.originX.addingReportingOverflow(layer.width)
        let (maxY, yOverflow) = layer.originY.addingReportingOverflow(layer.height)
        guard
            !rowOverflow,
            !countOverflow,
            !xOverflow,
            !yOverflow,
            layer.originX >= 0,
            layer.originY >= 0,
            layer.width > 0,
            layer.height > 0,
            maxX <= canvasSize.width,
            maxY <= canvasSize.height,
            layer.bytesPerRow == expectedBytesPerRow,
            layer.asset.uncompressedByteCount == expectedByteCount,
            layer.pixelFormat.encoding == expectedEncoding
        else {
            throw ProjectArchiveV2Error.invalidLayerSnapshot(layer.layerID)
        }
    }

    private func validate(_ entry: ProjectArchiveCanvasSnapshotEntry, canvasSize: CanvasSize, readerVersion: Int) throws {
        let descriptor = entry.descriptor
        let (expectedBytesPerRow, rowOverflow) = entry.width.multipliedReportingOverflow(by: entry.pixelFormat.encoding.bytesPerPixel)
        let (expectedByteCount, countOverflow) = entry.bytesPerRow.multipliedReportingOverflow(by: entry.height)
        guard
            !rowOverflow,
            !countOverflow,
            descriptor.kind == .flattenedCanvas,
            descriptor.thumbnailResourceID == nil,
            limits.supportsCanvasSize(descriptor.canvasSize),
            descriptor.canvasSize == canvasSize || readerVersion >= ProjectArchiveV2Manifest.independentSnapshotSizeReaderVersion,
            descriptor.canvasSize.width == entry.width,
            descriptor.canvasSize.height == entry.height,
            entry.width > 0,
            entry.height > 0,
            entry.bytesPerRow == expectedBytesPerRow,
            entry.asset.uncompressedByteCount == expectedByteCount,
            entry.pixelFormat != .grayscale8Unorm
        else {
            throw ProjectArchiveV2Error.invalidSavedSnapshot(descriptor.id)
        }
    }

    private func readAsset(
        _ descriptor: ProjectArchiveAssetDescriptor,
        from rootURL: URL,
        maximumUncompressedBytes: Int
    ) throws -> Data {
        try context?.check()
        guard descriptor.storedByteCount <= limits.maximumStoredAssetBytes else {
            throw ProjectArchiveV2Error.assetTooLarge(
                path: descriptor.relativePath,
                byteCount: descriptor.storedByteCount
            )
        }
        guard descriptor.uncompressedByteCount <= maximumUncompressedBytes else {
            throw ProjectArchiveV2Error.assetTooLarge(
                path: descriptor.relativePath,
                byteCount: descriptor.uncompressedByteCount
            )
        }

        let assetURL = try ProjectArchiveRelativePath.resolvedURL(
            in: rootURL,
            relativePath: descriptor.relativePath,
            fileManager: fileManager,
            requiresExistingFile: true
        )
        let values = try assetURL.resourceValues(forKeys: [.isRegularFileKey])
        guard values.isRegularFile == true else {
            throw ProjectArchiveV2Error.assetIsNotRegularFile(descriptor.relativePath)
        }
        let actualStoredByteCount = try fileByteCount(at: assetURL)
        guard actualStoredByteCount == descriptor.storedByteCount else {
            throw ProjectArchiveV2Error.storedByteCountMismatch(
                path: descriptor.relativePath,
                expected: descriptor.storedByteCount,
                actual: actualStoredByteCount
            )
        }

        let storedData = try Data(contentsOf: assetURL, options: [.mappedIfSafe])
        try context?.check()
        let decodedData: Data
        switch descriptor.compression {
        case .none:
            guard storedData.count == descriptor.uncompressedByteCount else {
                throw ProjectArchiveV2Error.storedByteCountMismatch(
                    path: descriptor.relativePath,
                    expected: descriptor.uncompressedByteCount,
                    actual: storedData.count
                )
            }
            decodedData = storedData
        case .zlib:
            decodedData = try ZlibCodec.decompress(
                storedData,
                expectedSize: descriptor.uncompressedByteCount
            )
        }

        try context?.check()
        guard ProjectReferenceImageHash.sha256Hex(decodedData) == descriptor.sha256 else {
            throw ProjectArchiveV2Error.checksumMismatch(descriptor.relativePath)
        }
        try context?.check()
        return decodedData
    }

    private func fileByteCount(at url: URL) throws -> Int {
        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        guard let number = attributes[.size] as? NSNumber else {
            throw ProjectArchiveV2Error.fileOperationFailed("无法读取 \(url.lastPathComponent) 的文件长度")
        }
        return number.intValue
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private static func expectedLayerResourceKeys(in document: ArtDocument) -> Set<ProjectArchiveLayerResourceKey> {
        var keys = Set(document.paintLayers.map {
            ProjectArchiveLayerResourceKey(layerID: $0.id, resourceKind: .content)
        })
        for layer in document.paintLayers where layer.mask != nil {
            keys.insert(ProjectArchiveLayerResourceKey(layerID: layer.id, resourceKind: .mask))
        }
        return keys
    }

    private static func estimatedReferenceDecodedBytes(
        width: Int,
        height: Int,
        maximumDimension: Int
    ) -> Int {
        guard width > 0, height > 0, maximumDimension > 0 else { return Int.max }
        let largestDimension = max(width, height)
        let scale = min(1, Double(maximumDimension) / Double(largestDimension))
        let decodedWidth = max(1, Int((Double(width) * scale).rounded(.up)))
        let decodedHeight = max(1, Int((Double(height) * scale).rounded(.up)))
        return saturatingMultiply(saturatingMultiply(decodedWidth, decodedHeight), 4)
    }

    private static func saturatingMultiply(_ lhs: Int, _ rhs: Int) -> Int {
        let (value, overflow) = lhs.multipliedReportingOverflow(by: rhs)
        return overflow ? Int.max : value
    }

    private static func saturatingAdd(_ lhs: Int, _ rhs: Int) -> Int {
        let (value, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? Int.max : value
    }
}

private struct ProjectArchiveLayerResourceKey: Hashable {
    var layerID: LayerID
    var resourceKind: LayerHistoryResourceKind
}
