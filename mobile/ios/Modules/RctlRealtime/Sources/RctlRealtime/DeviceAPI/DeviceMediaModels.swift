import Foundation

/// Filter kind for `GET /v1/media`.
public enum DeviceMediaFilter: String, CaseIterable, Sendable {
    case all
    case photo
    case video
}

/// Asset kind returned by `GET /v1/media` and `GET /v1/media_asset`.
public enum DeviceMediaKind: String, Equatable, Hashable, Sendable, Decodable {
    case photo
    case video
}

/// Limits shared between Photos API validation and viewers (matching `docs/MEDIA.md`
/// and `web/src/components/MediaPanel.tsx`).
public enum DeviceMediaLimits: Sendable {
    public static let defaultPageSize = 60
    public static let maxPageSize = 100
    public static let maxIDBytes = 128
    public static let maxDimension = 65_536
    public static let maxThumbnailBytes = 2 * 1_024 * 1_024
    public static let maxPreviewBytes = 10 * 1_024 * 1_024
    public static let maxVideoPreviewBytes: Int64 = 250 * 1_024 * 1_024
    public static let maxAnimatedPreviewBytes: Int64 = 50 * 1_024 * 1_024
    public static let maxShareBytes: Int64 = 100 * 1_024 * 1_024

    public static func isValidMediaID(_ id: String) -> Bool {
        guard !id.isEmpty, id.utf8.count <= maxIDBytes else { return false }
        return id.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && scalar.value > 0x20 && scalar.value < 0x7F && scalar != "/" && scalar != "\\"
        }
    }
}

/// One validated Photos library asset from `GET /v1/media` or `/v1/media_asset`.
public struct DeviceMediaAsset: Identifiable, Equatable, Hashable, Sendable, Decodable {
    public let id: String
    public let name: String
    /// Device-side path returned for LAN `/v1/pull_stream` downloads; never a local path.
    public let path: String
    public let kind: DeviceMediaKind
    public let size: Int64
    public let created: Int64
    public let width: Int?
    public let height: Int?
    public let duration: Double?
    public let isAnimated: Bool
    public let isLivePhoto: Bool
    public let motionPath: String?
    public let motionName: String?
    public let motionSize: Int64?
    public let isDeletable: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case path
        case kind = "type"
        case size
        case created
        case width
        case height
        case duration
        case animated
        case live
        case motionPath = "motion_path"
        case motionName = "motion_name"
        case motionSize = "motion_size"
        case deletable
    }

    public init(
        id: String,
        name: String,
        path: String,
        kind: DeviceMediaKind,
        size: Int64,
        created: Int64,
        width: Int? = nil,
        height: Int? = nil,
        duration: Double? = nil,
        isAnimated: Bool = false,
        isLivePhoto: Bool = false,
        motionPath: String? = nil,
        motionName: String? = nil,
        motionSize: Int64? = nil,
        isDeletable: Bool = false
    ) throws {
        guard DeviceMediaLimits.isValidMediaID(id),
              DeviceFilePath.isValidEntryName(name),
              let normalizedPath = DeviceFilePath.normalize(path),
              size >= 0 else {
            throw LocalDeviceAPIError.invalidResponse
        }
        if let width, width < 0 || width > DeviceMediaLimits.maxDimension {
            throw LocalDeviceAPIError.invalidResponse
        }
        if let height, height < 0 || height > DeviceMediaLimits.maxDimension {
            throw LocalDeviceAPIError.invalidResponse
        }
        if let duration, !duration.isFinite || duration < 0 {
            throw LocalDeviceAPIError.invalidResponse
        }
        let normalizedMotionPath: String?
        if let motionPath {
            guard let normalized = DeviceFilePath.normalize(motionPath) else {
                throw LocalDeviceAPIError.invalidResponse
            }
            normalizedMotionPath = normalized
        } else {
            normalizedMotionPath = nil
        }
        if let motionName, !DeviceFilePath.isValidEntryName(motionName) {
            throw LocalDeviceAPIError.invalidResponse
        }
        if let motionSize, motionSize < 0 {
            throw LocalDeviceAPIError.invalidResponse
        }

        self.id = id
        self.name = name
        self.path = normalizedPath
        self.kind = kind
        self.size = size
        self.created = created
        self.width = width
        self.height = height
        self.duration = duration
        self.isAnimated = isAnimated
        self.isLivePhoto = isLivePhoto
        self.motionPath = normalizedMotionPath
        self.motionName = motionName
        self.motionSize = motionSize
        self.isDeletable = isDeletable
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(String.self, forKey: .id)
        let name = try container.decode(String.self, forKey: .name)
        let path = try container.decode(String.self, forKey: .path)
        let kind = try container.decode(DeviceMediaKind.self, forKey: .kind)
        let size = try container.decode(Int64.self, forKey: .size)
        let created = try container.decode(Int64.self, forKey: .created)
        let width = try container.decodeIfPresent(Int.self, forKey: .width)
        let height = try container.decodeIfPresent(Int.self, forKey: .height)
        let duration = try container.decodeIfPresent(Double.self, forKey: .duration)
        let isAnimated = try container.decodeIfPresent(Bool.self, forKey: .animated) ?? false
        let isLivePhoto = try container.decodeIfPresent(Bool.self, forKey: .live) ?? false
        let motionPath = try container.decodeIfPresent(String.self, forKey: .motionPath)
        let motionName = try container.decodeIfPresent(String.self, forKey: .motionName)
        let motionSize = try container.decodeIfPresent(Int64.self, forKey: .motionSize)
        let isDeletable = try container.decodeIfPresent(Bool.self, forKey: .deletable) ?? false
        try self.init(
            id: id,
            name: name,
            path: path,
            kind: kind,
            size: size,
            created: created,
            width: width,
            height: height,
            duration: duration,
            isAnimated: isAnimated,
            isLivePhoto: isLivePhoto,
            motionPath: motionPath,
            motionName: motionName,
            motionSize: motionSize,
            isDeletable: isDeletable
        )
    }

    public var createdDate: Date {
        Date(timeIntervalSince1970: TimeInterval(created))
    }

    /// Size of the playable motion/animation payload in bytes.
    public var playableSize: Int64 {
        if isLivePhoto { return motionSize ?? 0 }
        return size
    }

    /// Whether the asset's motion or animated preview exceeds the bounded preview limit.
    public var exceedsPreviewLimit: Bool {
        if kind == .video { return size > DeviceMediaLimits.maxVideoPreviewBytes }
        if isLivePhoto { return (motionSize ?? 0) > DeviceMediaLimits.maxVideoPreviewBytes }
        if isAnimated { return size > DeviceMediaLimits.maxAnimatedPreviewBytes }
        return false
    }
}

/// Validated page from `GET /v1/media`.
public struct DeviceMediaPage: Equatable, Sendable, Decodable {
    public let items: [DeviceMediaAsset]
    public let total: Int
    public let next: Int?

    enum CodingKeys: String, CodingKey {
        case items
        case total
        case next
    }

    public init(items: [DeviceMediaAsset], total: Int, next: Int?) throws {
        guard items.count <= DeviceMediaLimits.maxPageSize, total >= 0 else {
            throw LocalDeviceAPIError.invalidResponse
        }
        if let next, next < 0 {
            throw LocalDeviceAPIError.invalidResponse
        }
        self.items = items
        self.total = total
        self.next = next
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let items = try container.decode([DeviceMediaAsset].self, forKey: .items)
        let total = try container.decode(Int.self, forKey: .total)
        let next = try container.decodeIfPresent(Int.self, forKey: .next)
        try self.init(items: items, total: total, next: next)
    }
}
