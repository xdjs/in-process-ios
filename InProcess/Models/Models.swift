import Foundation

enum AppError: LocalizedError {
    case message(String)
    case rejectedMedia(String)
    case transientNetwork(String)
    case sessionExpired
    var errorDescription: String? {
        switch self {
        case .message(let text), .rejectedMedia(let text), .transientNetwork(let text): text
        case .sessionExpired: "Your sign-in is no longer valid. Sign in again; your draft is saved."
        }
    }
}

enum NetworkErrorClassifier {
    static let transientURLErrorCodes: Set<URLError.Code> = [
        .notConnectedToInternet, .timedOut, .networkConnectionLost,
        .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
        .dataNotAllowed, .internationalRoamingOff, .callIsActive,
        .cannotLoadFromNetwork, .resourceUnavailable
    ]
    static let retryableGETErrorCodes: Set<URLError.Code> = [
        .timedOut, .networkConnectionLost, .cannotConnectToHost,
        .cannotFindHost, .dnsLookupFailed, .resourceUnavailable
    ]
    static func isTransient(_ error: Error) -> Bool {
        if case AppError.transientNetwork = error { return true }
        if let urlError = error as? URLError { return transientURLErrorCodes.contains(urlError.code) }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return transientURLErrorCodes.contains(URLError.Code(rawValue: nsError.code))
        }
        return false
    }
    static func isOffline(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            return urlError.code == .notConnectedToInternet || urlError.code == .dataNotAllowed || urlError.code == .internationalRoamingOff
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            let code = URLError.Code(rawValue: nsError.code)
            return code == .notConnectedToInternet || code == .dataNotAllowed || code == .internationalRoamingOff
        }
        return false
    }
    static func userMessage(for error: Error, fallback: String = "The connection was interrupted. Try again when you’re online. Your draft is saved.") -> String {
        if let appError = error as? AppError, let description = appError.errorDescription { return description }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet:
                return "You appear to be offline. Connect to the internet and try again."
            case .dataNotAllowed:
                return "Cellular data is turned off for this request. Connect to Wi-Fi or allow cellular data."
            case .timedOut:
                return "The request timed out on a slow connection. Try again shortly."
            case .networkConnectionLost, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed:
                return "Could not reach In Process right now. Try again when your connection improves."
            default:
                return fallback
            }
        }
        return (error as? LocalizedError)?.errorDescription ?? fallback
    }
}

struct AccountSnapshot: Codable, Equatable {
    let email: String
    let owner: String
    let identity: Identity
    let destination: Destination
    let savedAt: Date
}

struct LoginResponse: Decodable { let token: String; let social_wallet: String }
struct Identity: Codable, Equatable {
    struct Profile: Codable, Equatable { var username: String? }
    let artistAddress: String
    let profile: Profile?
    var displayName: String { profile?.username.flatMap { $0.isEmpty ? nil : $0 } ?? String(artistAddress.prefix(8)) + "…" }
}
struct Destination: Codable, Equatable {
    let address: String
    let name: String
    let chain_id: Int
}
enum CredentialKind: String, Codable { case bearer, artistKey }
struct APICredential: Equatable {
    let kind: CredentialKind
    let secret: String
    func authorize(_ request: inout URLRequest) {
        request.setValue(nil, forHTTPHeaderField: "Authorization")
        request.setValue(nil, forHTTPHeaderField: "x-api-key")
        switch kind {
        case .bearer: request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        case .artistKey: request.setValue(secret, forHTTPHeaderField: "x-api-key")
        }
    }
}
struct SavedSession: Codable, Equatable {
    let token: String
    let email: String
    let expiresAt: Date
    // Missing kind decodes as the legacy JWT format. Never infer kind from a prefix.
    var kind: CredentialKind = .bearer
    var owner: String?
    var keyID: String?
    var keyLabel: String?
    var rejected = false
    var credential: APICredential { APICredential(kind: kind, secret: token) }
    func isValid(at date: Date) -> Bool { !rejected && !token.isEmpty && (kind == .artistKey || expiresAt > date) }
    var isExpired: Bool { !isValid(at: Date()) }
    init(token: String, email: String, expiresAt: Date, kind: CredentialKind = .bearer, owner: String? = nil, rejected: Bool = false, keyID: String? = nil, keyLabel: String? = nil) {
        self.token = token; self.email = email; self.expiresAt = expiresAt
        self.kind = kind; self.owner = owner; self.rejected = rejected
        self.keyID = keyID; self.keyLabel = keyLabel
    }
    enum CodingKeys: String, CodingKey { case token, email, expiresAt, kind, owner, rejected, keyID, keyLabel }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        token = try c.decode(String.self, forKey: .token); email = try c.decode(String.self, forKey: .email)
        expiresAt = try c.decode(Date.self, forKey: .expiresAt)
        kind = try c.decodeIfPresent(CredentialKind.self, forKey: .kind) ?? .bearer
        owner = try c.decodeIfPresent(String.self, forKey: .owner)
        keyID = try c.decodeIfPresent(String.self, forKey: .keyID)
        keyLabel = try c.decodeIfPresent(String.self, forKey: .keyLabel)
        rejected = try c.decodeIfPresent(Bool.self, forKey: .rejected) ?? false
    }
    static func expiration(token: String) -> Date {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return Date() }
        var base64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = object["exp"] as? Double else { return Date() }
        // Used only for client expiry UX; the server verifies authenticity.
        return Date(timeIntervalSince1970: exp - 30)
    }
}

enum PublishStage: String, Codable {
    case draft, uploadingPhoto, uploadingMetadata, ready, submitting, uncertain, published
    var blocksEditing: Bool { self != .draft }
    var mayHavePublished: Bool { self == .submitting || self == .uncertain || self == .published }
}
struct Draft: Codable, Equatable {
    var id = UUID()
    var owner: String
    var destination: Destination
    var title = ""
    var description = ""
    var hasPhoto = false
    var stage: PublishStage = .draft
    var mediaURI: String?
    var posterURI: String?
    var metadataURI: String?
    var result: Publication?
    var createdAt = Date()
    // Optional fields keep existing saved drafts readable; missing means legacy JPEG.
    var sourceAssetID: String?
    var mediaMIME: String?
    var mediaExtension: String?
    var capturedAt: Date?
    var alterations: [String]?
    var mime: String { mediaMIME ?? "image/jpeg" }
    var isVideo: Bool { mime.hasPrefix("video/") }
    var photoFilename: String { "\(id.uuidString).\(mediaExtension ?? "jpg")" }
    var posterFilename: String { "\(id.uuidString)-poster.jpg" }
    var mediaObject: String { "\(id.uuidString.lowercased())-\(isVideo ? "video" : "photo").\(mediaExtension ?? "jpg")" }
    var posterObject: String { "\(id.uuidString.lowercased())-poster.jpg" }
    var metadataObject: String { "\(id.uuidString.lowercased())-metadata.json" }
}

struct MomentMetadata: Encodable {
    let name: String
    let description: String
    let image: String
    let animation_url: String
    let external_url = ""
    let content: Content
    struct Content: Encodable { let mime: String; let uri: String }
    init(draft: Draft, mediaURI: String, posterURI: String? = nil) {
        name = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        description = draft.description.trimmingCharacters(in: .whitespacesAndNewlines)
        image = posterURI ?? draft.posterURI ?? (draft.isVideo ? "" : mediaURI)
        animation_url = mediaURI
        content = Content(mime: draft.mime, uri: mediaURI)
    }
}

struct CreateMomentRequest: Encodable {
    struct Contract: Encodable { let address: String }
    struct Token: Encodable {
        let tokenMetadataURI: String
        let createReferral = "0x0000000000000000000000000000000000000000"
        let mintToCreatorCount = 1
        let salesConfig: SalesConfig
    }
    struct SalesConfig: Encodable {
        let type = "erc20Mint"
        let pricePerToken = "1000000"
        let saleStart: String
        let saleEnd = "18446744073709551615"
        let currency = "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913"
    }
    let account: String
    let contract: Contract
    let token: Token
    let chainId = 8453
    init(draft: Draft, metadataURI: String, now: Date = Date()) throws {
        guard draft.destination.chain_id == 8453, Self.isAddress(draft.owner), Self.isAddress(draft.destination.address) else {
            throw AppError.message("This version supports existing collections on Base. Check your default collection on In Process.")
        }
        account = draft.owner
        contract = Contract(address: draft.destination.address)
        token = Token(tokenMetadataURI: metadataURI, salesConfig: SalesConfig(saleStart: Self.saleStart(for: draft.capturedAt, now: now)))
    }
    /// Uses the photo's capture time as Unix seconds so In Process orders the timeline chronologically
    /// (`released_at` derives from `saleStart` when nonzero). Missing or pre-1970 dates fall back to
    /// `"0"` (onchain mint time); future dates clamp to `now` so collecting is never delayed.
    static func saleStart(for capturedAt: Date?, now: Date = Date()) -> String {
        guard let capturedAt else { return "0" }
        let seconds = Int64(min(capturedAt, now).timeIntervalSince1970)
        guard seconds > 0 else { return "0" }
        return String(seconds)
    }
    static func isAddress(_ value: String) -> Bool { value.range(of: "^0x[0-9a-fA-F]{40}$", options: .regularExpression) != nil }
}

struct Publication: Codable, Equatable {
    let contractAddress: String
    let tokenId: String
    let hash: String?
    let chainId: Int
    var websiteURL: URL {
        var url = URLComponents(string: "https://inprocess.world/create/success")!
        url.queryItems = [.init(name: "collection", value: contractAddress), .init(name: "tokenId", value: tokenId)]
        return url.url!
    }
    init(contractAddress: String, tokenId: String, hash: String?, chainId: Int) {
        self.contractAddress = contractAddress; self.tokenId = tokenId; self.hash = hash; self.chainId = chainId
    }
    enum CodingKeys: String, CodingKey { case contractAddress, tokenId, hash, chainId }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        contractAddress = try c.decode(String.self, forKey: .contractAddress)
        if let value = try? c.decode(String.self, forKey: .tokenId) { tokenId = value }
        else { tokenId = String(try c.decode(UInt64.self, forKey: .tokenId)) }
        hash = try c.decodeIfPresent(String.self, forKey: .hash)
        chainId = try c.decode(Int.self, forKey: .chainId)
    }
}

struct TimelineResponse: Codable, Equatable {
    struct Moment: Codable, Identifiable, Equatable {
        struct Creator: Codable, Equatable {
            let address: String
            let username: String?
            init(address: String, username: String? = nil) {
                self.address = address; self.username = username
            }
        }
        struct CollectionInfo: Codable, Equatable {
            let name: String?
        }
        struct Content: Codable, Equatable {
            let uri: String?
            let mime: String?
        }
        struct Metadata: Codable, Equatable {
            let name: String?
            let description: String?
            let image: String?
            let animation_url: String?
            let content: Content?
            init(name: String? = nil, description: String? = nil, image: String? = nil, animation_url: String? = nil, content: Content? = nil) {
                self.name = name; self.description = description; self.image = image
                self.animation_url = animation_url; self.content = content
            }
        }

        struct VideoPlayback: Codable, Equatable {
            let provider: String?
            let playback_id: String?
            let aspect_ratio: String?
            init(provider: String? = nil, playback_id: String? = nil, aspect_ratio: String? = nil) {
                self.provider = provider; self.playback_id = playback_id; self.aspect_ratio = aspect_ratio
            }
        }

        let momentID: String?
        let address: String
        let token_id: String
        let chain_id: Int
        let uri: String
        let created_at: String?
        let creator: Creator?
        let collection: CollectionInfo?
        let metadata: Metadata?
        let video: VideoPlayback?

        enum CodingKeys: String, CodingKey {
            case momentID = "id"
            case address, token_id, chain_id, uri, created_at, creator, collection, metadata, video
        }

        init(
            momentID: String? = nil,
            address: String,
            token_id: String,
            chain_id: Int = 8453,
            uri: String,
            created_at: String? = nil,
            creator: Creator? = nil,
            collection: CollectionInfo? = nil,
            metadata: Metadata? = nil,
            video: VideoPlayback? = nil
        ) {
            self.momentID = momentID; self.address = address; self.token_id = token_id
            self.chain_id = chain_id; self.uri = uri; self.created_at = created_at
            self.creator = creator; self.collection = collection; self.metadata = metadata
            self.video = video
        }

        var id: String { momentID ?? "\(chain_id):\(address.lowercased()):\(token_id)" }

        var title: String {
            let trimmed = metadata?.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? "Untitled" : trimmed
        }

        var detailDescription: String? {
            let trimmed = metadata?.description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }

        var collectionName: String? {
            let trimmed = collection?.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }

        var isVideo: Bool {
            if let mime = metadata?.content?.mime?.lowercased(), mime.hasPrefix("video/") { return true }
            if let playbackID = video?.playback_id?.trimmingCharacters(in: .whitespacesAndNewlines), !playbackID.isEmpty { return true }
            return false
        }

        var videoPlaybackURL: URL? {
            if let playbackID = video?.playback_id?.trimmingCharacters(in: .whitespacesAndNewlines), !playbackID.isEmpty {
                return URL(string: "https://stream.mux.com/\(playbackID).m3u8")
            }
            guard isVideo else { return nil }
            return Self.resolvedURL(metadata?.animation_url) ?? Self.resolvedURL(metadata?.content?.uri)
        }

        var mediaURL: URL? {
            if let image = Self.resolvedURL(metadata?.image) { return image }
            guard !isVideo else { return nil }
            return Self.resolvedURL(metadata?.content?.uri) ?? Self.resolvedURL(metadata?.animation_url)
        }

        var publishedDate: Date? {
            guard let created_at else { return nil }
            let withFractional = ISO8601DateFormatter()
            withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = withFractional.date(from: created_at) { return date }
            return ISO8601DateFormatter().date(from: created_at)
        }

        var websiteURL: URL? {
            let chain: String
            switch chain_id {
            case 1: chain = "eth"
            case 10: chain = "oeth"
            case 424: chain = "pgn"
            case 8453: chain = "base"
            case 42161: chain = "arb"
            case 81457: chain = "blast"
            case 84532: chain = "bsep"
            case 7777777: chain = "zora"
            default: return nil
            }
            return URL(string: "https://inprocess.world/collect/\(chain):\(address)/\(token_id)")
        }

        static func resolvedURL(_ raw: String?) -> URL? {
            guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
            if raw.hasPrefix("https://") || raw.hasPrefix("http://") { return URL(string: raw) }
            if raw.hasPrefix("ar://") { return URL(string: "https://arweave.net/\(raw.dropFirst(5))") }
            if raw.hasPrefix("ipfs://") { return URL(string: "https://ipfs.decentralized-content.com/ipfs/\(raw.dropFirst(7))") }
            #if DEBUG
            if raw.hasPrefix("file://") { return URL(string: raw) }
            #endif
            return nil
        }
    }
    struct Pagination: Codable, Equatable {
        let page: Int?
        let limit: Int?
        let total_pages: Int
        init(page: Int? = nil, limit: Int? = nil, total_pages: Int) {
            self.page = page; self.limit = limit; self.total_pages = total_pages
        }
    }
    let moments: [Moment]
    let pagination: Pagination
}
