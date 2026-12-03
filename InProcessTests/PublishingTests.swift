import XCTest
import UIKit
import ImageIO
@testable import InProcess

@MainActor final class PublishingTests: XCTestCase {
    let owner = "0x1111111111111111111111111111111111111111"
    let collection = Destination(address: "0x2222222222222222222222222222222222222222", name: "Process", chain_id: 8453)

    func makeModel() throws -> (AppModel, StubAPI) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try DraftStore(directory: directory)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let api = StubAPI(owner: owner, collection: collection)
        let model = AppModel(api: api, sessions: MemorySessions(), drafts: store)
        model.identity = Identity(artistAddress: owner, profile: .init(username: "Local test"))
        model.destination = collection
        model.session = SavedSession(token: "test-only", email: "test@example.invalid", expiresAt: Date().addingTimeInterval(3600))
        let draft = Draft(owner: owner, destination: collection)
        try store.save(draft); model.draft = draft
        try model.acceptPhoto(photoData())
        return (model, api)
    }
    func photoData() -> Data {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 60, height: 40), format: format).jpegData(withCompressionQuality: 0.8) { ctx in
            UIColor.orange.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 60, height: 40))
        }
    }
    func testPublicationUsesAuthenticatedAccountAndConfirmedResult() async throws {
        #if targetEnvironment(simulator)
        XCTAssertTrue(PublishUITestService.isHostedUnitTest)
        XCTAssertThrowsError(try InProcessAPI(), "Hosted tests must reject live services before reading saved accounts.")
        #endif
        let (model, api) = try makeModel()
        await model.publish()
        XCTAssertEqual(model.draft?.stage, .published)
        XCTAssertEqual(api.creates, 1)
        XCTAssertEqual(api.uploads, 2)
        XCTAssertEqual(model.draft?.result?.tokenId, "7")
        await model.publish()
        XCTAssertEqual(api.creates, 1)
    }
    func testLostCreateResponseLocksRetryAcrossRestartAndReconciles() async throws {
        let (model, api) = try makeModel(); api.failCreate = true
        await model.publish()
        XCTAssertEqual(model.draft?.stage, .uncertain)
        XCTAssertFalse(model.canPublish)
        await model.publish(); XCTAssertEqual(api.creates, 1)
        let recovered = try XCTUnwrap(model.drafts.load())
        XCTAssertEqual(recovered.stage, .uncertain)
        api.reconciled = Publication(contractAddress: collection.address, tokenId: "7", hash: nil, chainId: 8453)
        await model.checkPublication()
        XCTAssertEqual(model.draft?.stage, .published)
        XCTAssertEqual(api.creates, 1)
    }
    func testSubmittingRestoresAsUncertainAndCannotBeDeleted() throws {
        let (model, _) = try makeModel()
        var draft = try XCTUnwrap(model.draft); draft.stage = .submitting
        try model.drafts.save(draft)
        XCTAssertEqual(try model.drafts.load()?.stage, .uncertain)
        XCTAssertThrowsError(try model.drafts.remove(draft))
    }
    func testFailedMetadataTransferReusesPhotoAndFreezesEdits() async throws {
        let (model, api) = try makeModel(); api.failMetadataOnce = true
        await model.publish()
        XCTAssertEqual(model.draft?.stage, .uploadingMetadata)
        XCTAssertEqual(api.creates, 0)
        model.edit(title: "Changed after upload")
        XCTAssertEqual(model.draft?.title, "")
        await model.publish()
        XCTAssertEqual(api.uploads, 3) // photo, failed metadata, resumed metadata
        XCTAssertEqual(api.creates, 1)
    }
    func testExpiredSessionAndWrongAccountNeverUpload() async throws {
        let (model, api) = try makeModel()
        model.session = SavedSession(token: "expired", email: "test@example.invalid", expiresAt: .distantPast)
        await model.publish(); XCTAssertEqual(api.uploads, 0); XCTAssertNil(model.identity)
        let (otherModel, otherAPI) = try makeModel()
        otherAPI.owner = "0x3333333333333333333333333333333333333333"
        await otherModel.publish(); XCTAssertEqual(otherAPI.uploads, 0); XCTAssertEqual(otherAPI.creates, 0)
    }
    func testMissingIndexedMomentDoesNotEnableRetry() async throws {
        let (model, api) = try makeModel(); api.failCreate = true
        await model.publish(); await model.checkPublication()
        XCTAssertEqual(model.draft?.stage, .uncertain); XCTAssertFalse(model.canPublish); XCTAssertEqual(api.creates, 1)
    }
    func testDefaultsUseExactUSDCUnitsAndOmitSupplyAndSplits() throws {
        let draft = Draft(owner: owner, destination: collection)
        let data = try JSONEncoder().encode(CreateMomentRequest(draft: draft, metadataURI: "https://example.invalid/metadata.json"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let token = try XCTUnwrap(object["token"] as? [String: Any])
        let sale = try XCTUnwrap(token["salesConfig"] as? [String: String])
        XCTAssertEqual(sale["pricePerToken"], "1000000"); XCTAssertEqual(sale["saleEnd"], "18446744073709551615")
        XCTAssertEqual(sale["currency"], "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913")
        XCTAssertNil(token["maxSupply"]); XCTAssertNil(object["splits"])
        let metadata = try JSONEncoder().encode(MomentMetadata(draft: draft, mediaURI: "https://example.invalid/photo.jpg"))
        XCTAssertTrue(String(decoding: metadata, as: UTF8.self).contains("\"name\":\"\""))
    }
    func testPhotoPreparationPreservesSupportedJPEGBytes() throws {
        let input = photoData()
        let prepared = try PhotoProcessor.prepare(input)
        XCTAssertEqual(prepared, input)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(prepared as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, "public.jpeg")
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
        XCTAssertNil(properties[kCGImagePropertyGPSDictionary as String])
        XCTAssertThrowsError(try PhotoProcessor.prepare(Data("not an image".utf8)))
    }
    func testPhotoPreparationPreservesOrientationAndLocation() throws {
        let image = try XCTUnwrap(UIImage(data: photoData())?.cgImage)
        let input = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(input, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: 6, kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 40.0]] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let output = try PhotoProcessor.prepare(input as Data)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(output as CFData, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
        XCTAssertEqual(properties[kCGImagePropertyPixelWidth as String] as? Int, 60)
        XCTAssertEqual(properties[kCGImagePropertyPixelHeight as String] as? Int, 40)
        XCTAssertEqual(properties[kCGImagePropertyOrientation as String] as? Int, 6)
        XCTAssertNotNil(properties[kCGImagePropertyGPSDictionary as String])
        XCTAssertEqual(output, input as Data)
    }
    // Media type evals (docs/media-type-evals.md): Simulator layer.
    func testMediaTypeFormatAcceptsOnlyVerifiedStillTypes() throws {
        let accepted = [("public.jpeg", "image/jpeg", "jpg"), ("public.png", "image/png", "png"),
                        ("public.heic", "image/heic", "heic"), ("public.heif", "image/heif", "heif")]
        for (identifier, mime, ext) in accepted {
            let format = try PhotoProcessor.format(identifier)
            XCTAssertEqual(format.mime, mime); XCTAssertEqual(format.ext, ext)
        }
        // Types the service's web client handles that this app must refuse, not convert.
        let refused = ["com.compuserve.gif", "org.webmproject.webp", "public.tiff", "public.svg-image",
                       "com.adobe.raw-image", "public.avif", "com.apple.quicktime-movie", "public.mpeg-4",
                       "public.mp3", "com.adobe.pdf", "public.plain-text", "org.khronos.glb", ""]
        for identifier in refused {
            XCTAssertThrowsError(try PhotoProcessor.format(identifier), identifier)
        }
    }
    func testMediaTypeRejectsGIFAndTIFFBytesWithoutConversion() throws {
        let image = try XCTUnwrap(UIImage(data: photoData())?.cgImage)
        func encode(_ type: String, frames: Int) throws -> Data {
            let output = NSMutableData()
            let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, type as CFString, frames, nil))
            for _ in 0..<frames { CGImageDestinationAddImage(destination, image, nil) }
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            return output as Data
        }
        for (type, frames) in [("com.compuserve.gif", 1), ("com.compuserve.gif", 3), ("public.tiff", 1)] {
            let input = try encode(type, frames: frames)
            XCTAssertThrowsError(try PhotoProcessor.inspect(input), "\(type) x\(frames)")
            XCTAssertThrowsError(try PhotoProcessor.prepare(input), "\(type) x\(frames)")
        }
        // Supported bytes still pass through byte-identical in the same run.
        let jpeg = photoData()
        XCTAssertEqual(try PhotoProcessor.inspect(jpeg).data, jpeg)
        XCTAssertEqual(try PhotoProcessor.inspect(jpeg).mime, "image/jpeg")
    }
    func testMediaTypeHEIFIsAcceptedByTheAppButNotByTheEndpointGate() throws {
        // Characterizes the current mismatch recorded as MEDIA-HEIF; not a statement of intended behavior.
        XCTAssertEqual(try PhotoProcessor.format("public.heif").mime, "image/heif")
        func accepts(_ mime: String, _ ext: String) -> Bool {
            let url = URL(string: "https://zzgteesackezhtnuqfyw.supabase.co/storage/v1/object/in_process_files/\(UUID().uuidString)-photo.\(ext)")!
            var request = URLRequest(url: url); request.httpMethod = "POST"
            request.setValue(mime, forHTTPHeaderField: "Content-Type")
            request.setValue("k", forHTTPHeaderField: "apikey"); request.setValue("Bearer k", forHTTPHeaderField: "Authorization")
            request.setValue("false", forHTTPHeaderField: "x-upsert")
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
            return PhotoKitTransfer.acceptsEndpointPreflight(upload: request, response: response)
        }
        XCTAssertTrue(accepts("image/heic", "heic"))
        XCTAssertFalse(accepts("image/heif", "heif"))
    }
    func testSaleStartEncodesCaptureTimestampAndHandlesEdgeCases() throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        func encodedSaleStart(capturedAt: Date?) throws -> String {
            var draft = Draft(owner: owner, destination: collection)
            draft.capturedAt = capturedAt
            let data = try JSONEncoder().encode(CreateMomentRequest(draft: draft, metadataURI: "https://example.invalid/metadata.json", now: now))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let token = try XCTUnwrap(object["token"] as? [String: Any])
            let sale = try XCTUnwrap(token["salesConfig"] as? [String: String])
            return try XCTUnwrap(sale["saleStart"])
        }
        XCTAssertEqual(try encodedSaleStart(capturedAt: nil), "0")
        XCTAssertEqual(try encodedSaleStart(capturedAt: Date(timeIntervalSince1970: 1_700_000_000)), "1700000000")
        XCTAssertEqual(try encodedSaleStart(capturedAt: Date(timeIntervalSince1970: -86_400)), "0")
        XCTAssertEqual(try encodedSaleStart(capturedAt: Date(timeIntervalSince1970: 1_900_000_000)), "1750000000")
    }
    func testPhotoProcessorExtractsEXIFCaptureDateAndManualPublishUsesIt() async throws {
        let image = try XCTUnwrap(UIImage(data: photoData())?.cgImage)
        func jpegWithExif(_ exif: [CFString: Any]) throws -> Data {
            let output = NSMutableData()
            let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, [kCGImagePropertyExifDictionary: exif] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            return output as Data
        }
        let withOffset = try jpegWithExif([
            kCGImagePropertyExifDateTimeOriginal: "2024:06:15 14:30:00",
            kCGImagePropertyExifOffsetTimeOriginal: "-07:00",
        ])
        let inspected = try PhotoProcessor.inspect(withOffset)
        XCTAssertEqual(inspected.capturedAt?.timeIntervalSince1970, 1_718_487_000)

        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let noOffsetDate = PhotoProcessor.captureDate(
            from: [kCGImagePropertyExifDictionary as String: [kCGImagePropertyExifDateTimeOriginal as String: "2024:06:15 21:30:00"]],
            fallbackTimeZone: utc
        )
        XCTAssertEqual(noOffsetDate?.timeIntervalSince1970, 1_718_487_000)
        XCTAssertNil(try PhotoProcessor.inspect(photoData()).capturedAt)

        let (model, api) = try makeModel()
        try model.acceptPhoto(withOffset)
        XCTAssertEqual(model.draft?.capturedAt?.timeIntervalSince1970, 1_718_487_000)
        await model.publish()
        XCTAssertEqual(api.createdRequests.last?.token.salesConfig.saleStart, "1718487000")

        let (removedModel, _) = try makeModel()
        try removedModel.acceptPhoto(withOffset)
        removedModel.removePhoto()
        XCTAssertNil(removedModel.draft?.capturedAt)
    }

    func testTimelineResponseDecodingAndURLResolution() throws {
        let json = """
        {
          "status": "success",
          "moments": [
            {
              "id": "moment-uuid-1",
              "address": "0x599e831da71bd2b8d0f52a2a3831844c6c0c016d",
              "token_id": "42",
              "chain_id": 8453,
              "uri": "ar://meta-tx",
              "created_at": "2026-10-29T17:11:27.539297+00:00",
              "creator": { "address": "0x1111111111111111111111111111111111111111", "username": "artist" },
              "collection": { "name": "Studio Notes" },
              "metadata": {
                "name": "Morning study",
                "description": "Oil on linen",
                "image": "ar://image-tx-id"
              }
            },
            {
              "address": "0x599e831da71bd2b8d0f52a2a3831844c6c0c016d",
              "token_id": "41",
              "chain_id": 84532,
              "uri": "ipfs://meta-cid",
              "created_at": "2026-10-28T12:00:00Z",
              "metadata": {
                "name": "   ",
                "content": { "uri": "ipfs://bafy123", "mime": "image/jpeg" }
              }
            }
          ],
          "pagination": { "page": 1, "limit": 24, "total_pages": 3 }
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(TimelineResponse.self, from: json)
        XCTAssertEqual(decoded.moments.count, 2)
        XCTAssertEqual(decoded.pagination.total_pages, 3)

        let first = decoded.moments[0]
        XCTAssertEqual(first.id, "moment-uuid-1")
        XCTAssertEqual(first.title, "Morning study")
        XCTAssertEqual(first.detailDescription, "Oil on linen")
        XCTAssertEqual(first.collectionName, "Studio Notes")
        XCTAssertEqual(first.mediaURL?.absoluteString, "https://arweave.net/image-tx-id")
        XCTAssertNotNil(first.publishedDate)
        XCTAssertEqual(first.websiteURL?.absoluteString, "https://inprocess.world/collect/base:0x599e831da71bd2b8d0f52a2a3831844c6c0c016d/42")

        let second = decoded.moments[1]
        XCTAssertEqual(second.id, "84532:0x599e831da71bd2b8d0f52a2a3831844c6c0c016d:41")
        XCTAssertEqual(second.title, "Untitled")
        XCTAssertNil(second.detailDescription)
        XCTAssertEqual(second.mediaURL?.absoluteString, "https://ipfs.decentralized-content.com/ipfs/bafy123")
        XCTAssertNotNil(second.publishedDate)
        XCTAssertEqual(second.websiteURL?.absoluteString, "https://inprocess.world/collect/bsep:0x599e831da71bd2b8d0f52a2a3831844c6c0c016d/41")

        for (chainID, prefix) in [(1, "eth"), (10, "oeth"), (424, "pgn"), (8453, "base"), (42161, "arb"), (81457, "blast"), (84532, "bsep"), (7777777, "zora")] {
            let moment = TimelineResponse.Moment(address: "0x599e831da71bd2b8d0f52a2a3831844c6c0c016d", token_id: "9", chain_id: chainID, uri: "ar://chain")
            XCTAssertEqual(moment.websiteURL?.absoluteString, "https://inprocess.world/collect/\(prefix):0x599e831da71bd2b8d0f52a2a3831844c6c0c016d/9")
        }

        let unknownChainMoment = TimelineResponse.Moment(address: "0x599e831da71bd2b8d0f52a2a3831844c6c0c016d", token_id: "9", chain_id: 999999, uri: "ar://other")
        XCTAssertNil(unknownChainMoment.websiteURL)
    }

    func testLoadPostsPaginatesDeduplicatesRefreshesAndClearsOnSignOut() async throws {
        let (model, api) = try makeModel()
        let m1 = TimelineResponse.Moment(momentID: "m1", address: collection.address, token_id: "3", uri: "https://example.invalid/3", metadata: .init(name: "Third"))
        let m2 = TimelineResponse.Moment(momentID: "m2", address: collection.address, token_id: "2", uri: "https://example.invalid/2", metadata: .init(name: "Second"))
        let m3 = TimelineResponse.Moment(momentID: "m3", address: collection.address, token_id: "1", uri: "https://example.invalid/1", metadata: .init(name: "First"))
        api.timelinePages = [1: [m1, m2], 2: [m2, m3]]
        api.timelineTotalPages = 2

        await model.loadPosts(reset: true)
        XCTAssertEqual(model.posts.map(\.id), ["m1", "m2"])
        XCTAssertTrue(model.hasLoadedPosts)
        XCTAssertTrue(model.hasMorePosts)
        XCTAssertEqual(api.timelineRequests.count, 1)
        XCTAssertEqual(api.timelineRequests.first?.artist, owner)
        XCTAssertEqual(api.timelineRequests.first?.page, 1)

        await model.loadPosts(reset: false)
        XCTAssertEqual(model.posts.map(\.id), ["m1", "m2", "m3"])
        XCTAssertFalse(model.hasMorePosts)

        // Calling loadPosts(reset: false) when no more pages exist is a no-op.
        await model.loadPosts(reset: false)
        XCTAssertEqual(api.timelineRequests.count, 2)

        // Error preserves existing posts and records postsError.
        api.failTimeline = true
        await model.loadPosts(reset: true)
        XCTAssertNotNil(model.postsError)
        XCTAssertEqual(model.posts.map(\.id), ["m1", "m2", "m3"])

        // Sign out clears posts state.
        model.signOut()
        XCTAssertTrue(model.posts.isEmpty)
        XCTAssertFalse(model.hasLoadedPosts)
        XCTAssertNil(model.postsError)
    }

    func testVideoFormatAcceptsVerifiedVideoTypes() throws {
        let accepted = [
            ("com.apple.quicktime-movie", "video/quicktime", "mov"),
            ("public.mpeg-4", "video/mp4", "mp4"),
            ("com.apple.m4v-video", "video/mp4", "m4v"),
        ]
        for (identifier, mime, ext) in accepted {
            let format = try PhotoProcessor.videoFormat(identifier)
            XCTAssertEqual(format.mime, mime)
            XCTAssertEqual(format.ext, ext)
            let media = try PhotoProcessor.mediaFormat(identifier)
            XCTAssertEqual(media.mime, mime)
            XCTAssertEqual(media.ext, ext)
        }
        let refused = ["public.jpeg", "com.compuserve.gif", "public.mp3", "com.adobe.pdf", ""]
        for identifier in refused {
            XCTAssertThrowsError(try PhotoProcessor.videoFormat(identifier), identifier)
        }
    }

    func testVideoMomentMetadataUsesPosterForImageAndVideoForAnimationAndContent() throws {
        var draft = Draft(owner: owner, destination: collection)
        draft.title = "Studio clip"
        draft.mediaMIME = "video/quicktime"
        draft.mediaExtension = "mov"
        draft.posterURI = "https://example.invalid/poster.jpg"
        XCTAssertTrue(draft.isVideo)
        XCTAssertTrue(draft.mediaObject.hasSuffix("-video.mov"))
        XCTAssertTrue(draft.posterObject.hasSuffix("-poster.jpg"))

        let meta = MomentMetadata(draft: draft, mediaURI: "https://example.invalid/clip.mov")
        XCTAssertEqual(meta.image, "https://example.invalid/poster.jpg")
        XCTAssertEqual(meta.animation_url, "https://example.invalid/clip.mov")
        XCTAssertEqual(meta.content.mime, "video/quicktime")
        XCTAssertEqual(meta.content.uri, "https://example.invalid/clip.mov")

        draft.posterURI = nil
        let withoutPoster = MomentMetadata(draft: draft, mediaURI: "https://example.invalid/clip.mov")
        XCTAssertEqual(withoutPoster.image, "")
        XCTAssertEqual(withoutPoster.animation_url, "https://example.invalid/clip.mov")
    }

    func testTimelineVideoMomentPrefersMuxPlaybackAndPosterMediaURL() throws {
        let json = """
        {
          "moments": [
            {
              "id": "vid-1",
              "address": "0x2222222222222222222222222222222222222222",
              "token_id": "10",
              "chain_id": 8453,
              "uri": "ar://meta1",
              "metadata": {
                "name": "Mux Clip",
                "image": "ar://poster1",
                "animation_url": "ar://rawvideo1",
                "content": { "mime": "video/mp4", "uri": "ar://rawvideo1" }
              },
              "video": { "provider": "mux", "playback_id": "muxPlay123", "aspect_ratio": "16:9" }
            },
            {
              "id": "vid-2",
              "address": "0x2222222222222222222222222222222222222222",
              "token_id": "11",
              "chain_id": 8453,
              "uri": "ar://meta2",
              "metadata": {
                "name": "Preparing Clip",
                "animation_url": "ar://rawvideo2",
                "content": { "mime": "video/quicktime", "uri": "ar://rawvideo2" }
              }
            }
          ],
          "pagination": { "page": 1, "limit": 24, "total_pages": 1 }
        }
        """
        let response = try JSONDecoder().decode(TimelineResponse.self, from: Data(json.utf8))
        XCTAssertEqual(response.moments.count, 2)

        let muxMoment = response.moments[0]
        XCTAssertTrue(muxMoment.isVideo)
        XCTAssertEqual(muxMoment.videoPlaybackURL?.absoluteString, "https://stream.mux.com/muxPlay123.m3u8")
        XCTAssertEqual(muxMoment.mediaURL?.absoluteString, "https://arweave.net/poster1")

        let preparingMoment = response.moments[1]
        XCTAssertTrue(preparingMoment.isVideo)
        XCTAssertEqual(preparingMoment.videoPlaybackURL?.absoluteString, "https://arweave.net/rawvideo2")
        // Video without a poster image must not return the raw video URL as a still image URL.
        XCTAssertNil(preparingMoment.mediaURL)
    }

    func testManualVideoPublishStreamsFileAndUploadsPoster() async throws {
        let (model, api) = try makeModel()

        let tempVideo = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mov")
        try Data("synthetic-video-bytes".utf8).write(to: tempVideo)
        defer { try? FileManager.default.removeItem(at: tempVideo) }

        let posterBytes = photoData()
        let posterImage = try XCTUnwrap(UIImage(data: posterBytes))
        let captured = Date(timeIntervalSince1970: 1_710_000_000)
        let inspected = PreparedVideo(
            fileURL: tempVideo,
            mime: "video/quicktime",
            fileExtension: "mov",
            posterJPEG: posterBytes,
            posterImage: posterImage,
            capturedAt: captured
        )
        try model.acceptVideo(inspected, sourceAssetID: "video-asset-1")
        XCTAssertEqual(model.draft?.isVideo, true)
        XCTAssertEqual(model.draft?.capturedAt, captured)
        XCTAssertNotNil(model.photo)

        await model.publish()
        XCTAssertEqual(model.draft?.stage, PublishStage.published)
        XCTAssertEqual(api.creates, 1)
        XCTAssertEqual(api.createdRequests.first?.token.salesConfig.saleStart, "1710000000")
        XCTAssertEqual(api.uploadedObjects.map(\.contentType), ["video/quicktime", "image/jpeg", "application/json"])
        let metadataJSON = try XCTUnwrap(api.uploadedObjects.last?.data)
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: metadataJSON) as? [String: Any])
        XCTAssertTrue((decoded["image"] as? String)?.hasSuffix("-poster.jpg") == true)
        XCTAssertTrue((decoded["animation_url"] as? String)?.hasSuffix("-video.mov") == true)
        let content = try XCTUnwrap(decoded["content"] as? [String: String])
        XCTAssertEqual(content["mime"], "video/quicktime")
        XCTAssertTrue(content["uri"]?.hasSuffix("-video.mov") == true)
    }

    @MainActor func testColdOfflineLaunchHydratesCachedAccountAndPostsWithoutBlocking() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let drafts = try DraftStore(directory: dir)
        let sessions = MemorySessions()
        let savedSession = SavedSession(token: "art_sk_cached", email: "artist@example.com", expiresAt: .distantFuture, kind: .artistKey, owner: owner)
        sessions.value = savedSession
        let cachedIdentity = Identity(artistAddress: owner, profile: .init(username: "Cached Artist"))
        drafts.saveAccount(AccountSnapshot(email: "artist@example.com", owner: owner, identity: cachedIdentity, destination: collection, savedAt: Date()))
        let cachedMoment = TimelineResponse.Moment(
            momentID: "cached-1",
            address: collection.address,
            token_id: "1",
            uri: "ar://meta-1",
            metadata: .init(name: "Offline Post", image: "ar://img-1")
        )
        drafts.savePosts([cachedMoment], for: owner)

        let api = StubAPI(owner: owner, collection: collection)
        api.identityError = URLError(.notConnectedToInternet)
        api.timelineError = URLError(.notConnectedToInternet)

        let model = AppModel(api: api, sessions: sessions, drafts: drafts)
        await model.restore()

        XCTAssertFalse(model.restoringSession)
        XCTAssertTrue(model.isAuthenticated)
        XCTAssertEqual(model.identity?.displayName, "Cached Artist")
        XCTAssertEqual(model.posts.map(\.id), ["cached-1"])
        XCTAssertNil(model.error)

        // Wait briefly for the background refresh task to observe offline error and verify it does not sign out or error.
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(model.isAuthenticated)
        XCTAssertNil(model.error)
    }

    @MainActor func testBackgroundRefreshInvalidatesOn401ButNotTransientOffline() async throws {
        let (model, api) = try makeModel()
        let drafts = model.drafts
        await model.refreshAccountInBackground()
        XCTAssertTrue(model.isAuthenticated)
        XCTAssertNotNil(drafts.loadAccount())

        // Transient timeout during background refresh must keep the user signed in with no error banner.
        api.identityError = URLError(.timedOut)
        await model.refreshAccountInBackground()
        XCTAssertTrue(model.isAuthenticated)
        XCTAssertNil(model.error)

        // Explicit 401 session expiry must sign out and clear cached account/posts.
        api.identityError = AppError.sessionExpired
        await model.refreshAccountInBackground()
        XCTAssertFalse(model.isAuthenticated)
        XCTAssertNil(drafts.loadAccount())
        XCTAssertEqual(drafts.loadPosts(for: owner), [])
        XCTAssertNotNil(model.error)
    }

    @MainActor func testLoadPostsPreservesCacheOfflineAndRecoversOnReconnect() async throws {
        let (model, api) = try makeModel()
        let drafts = model.drafts
        await model.restore()
        let first = TimelineResponse.Moment(
            momentID: "m-1",
            address: collection.address,
            token_id: "1",
            uri: "ar://meta-1",
            metadata: .init(name: "First", image: "ar://img-1")
        )
        api.timelinePages = [1: [first]]
        api.timelineTotalPages = 1
        await model.loadPosts(reset: true)
        XCTAssertEqual(model.posts.map(\.id), ["m-1"])
        XCTAssertEqual(drafts.loadPosts(for: owner).map(\.id), ["m-1"])

        // Offline refresh preserves previously loaded posts and shows contextual offline message.
        api.timelineError = URLError(.notConnectedToInternet)
        model.route = .posts
        await model.loadPosts(reset: true)
        XCTAssertEqual(model.posts.map(\.id), ["m-1"])
        XCTAssertEqual(model.postsError, "You’re offline. Showing saved posts.")

        // Reconnect automatically refreshes posts and clears error.
        let second = TimelineResponse.Moment(
            momentID: "m-2",
            address: collection.address,
            token_id: "2",
            uri: "ar://meta-2",
            metadata: .init(name: "Second", image: "ar://img-2")
        )
        api.timelineError = nil
        api.timelinePages = [1: [second, first]]
        await model.connectivityRestored()
        XCTAssertEqual(model.posts.map(\.id), ["m-2", "m-1"])
        XCTAssertNil(model.postsError)
    }

    func testInProcessAPIRetriesIdempotentGETButNeverRetriesCreateOrOffline() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RetryStubURLProtocol.self]
        let session = URLSession(configuration: config)
        let api = try InProcessAPI(testSession: session, baseURL: URL(string: "https://unit.invalid/api")!, retryDelays: [.zero, .zero])
        let token = APICredential(kind: .artistKey, secret: "art_sk_test")

        // 1. Idempotent GET retries transient 503 and timeout, succeeding on 3rd attempt.
        var getAttempts = 0
        RetryStubURLProtocol.handler = { request in
            getAttempts += 1
            if getAttempts == 1 {
                let res = HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
                return (Data(), res)
            }
            if getAttempts == 2 {
                throw URLError(.timedOut)
            }
            let json = #"{"artistAddress":"0x1111111111111111111111111111111111111111","profile":{"username":"Recovered"}}"#
            let res = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(json.utf8), res)
        }
        let identity = try await api.identity(token: token)
        XCTAssertEqual(getAttempts, 3)
        XCTAssertEqual(identity.displayName, "Recovered")

        // 2. Offline GET fails fast in 1 attempt (does not waste retries when offline).
        var offlineAttempts = 0
        RetryStubURLProtocol.handler = { _ in
            offlineAttempts += 1
            throw URLError(.notConnectedToInternet)
        }
        do {
            _ = try await api.identity(token: token)
            XCTFail("Expected offline error")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .notConnectedToInternet)
        }
        XCTAssertEqual(offlineAttempts, 1)

        // 3. Non-idempotent POST moment/create NEVER retries on 503 (prevents duplicate mints).
        var createAttempts = 0
        RetryStubURLProtocol.handler = { request in
            createAttempts += 1
            let res = HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
            return (Data(), res)
        }
        let draft = Draft(owner: owner, destination: collection)
        do {
            _ = try await api.create(CreateMomentRequest(draft: draft, metadataURI: "https://unit.invalid/meta.json"), token: token)
            XCTFail("Expected 503 failure")
        } catch AppError.transientNetwork {
            // Expected transient classification.
        }
        XCTAssertEqual(createAttempts, 1)
    }

    @MainActor func testVerifyAccountForSetupRefreshesChangedCollectionAndRejectsOfflineCache() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let drafts = try DraftStore(directory: directory)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let oldCollection = collection
        let newCollection = Destination(address: "0x3333333333333333333333333333333333333333", name: "Updated", chain_id: 8453)
        let cachedIdentity = Identity(artistAddress: owner, profile: .init(username: "Cached Artist"))
        drafts.saveAccount(AccountSnapshot(email: "artist@example.com", owner: owner, identity: cachedIdentity, destination: oldCollection, savedAt: Date()))
        let sessions = MemorySessions()
        sessions.value = SavedSession(token: "art_sk_cached", email: "artist@example.com", expiresAt: .distantFuture, kind: .artistKey, owner: owner)

        let api = StubAPI(owner: owner, collection: newCollection)
        api.identityError = URLError(.notConnectedToInternet)
        let model = AppModel(api: api, sessions: sessions, drafts: drafts)
        await model.restore()
        XCTAssertEqual(model.destination?.address, oldCollection.address)
        XCTAssertFalse(model.accountVerifiedThisLaunch)

        // While offline, setup verification must fail rather than saving the unverified cached collection.
        let verifiedOffline = await model.verifyAccountForSetup()
        XCTAssertFalse(verifiedOffline)

        // Once online, setup verification refreshes to the updated default collection.
        api.identityError = nil
        let verifiedOnline = await model.verifyAccountForSetup()
        XCTAssertTrue(verifiedOnline)
        XCTAssertTrue(model.accountVerifiedThisLaunch)
        XCTAssertEqual(model.destination?.address, newCollection.address)
    }

    @MainActor func testBackgroundRefreshClearsCachedSignInOnNonTransientAccountRejection() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let drafts = try DraftStore(directory: directory)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let cachedIdentity = Identity(artistAddress: owner, profile: .init(username: "Cached Artist"))
        drafts.saveAccount(AccountSnapshot(email: "artist@example.com", owner: owner, identity: cachedIdentity, destination: collection, savedAt: Date()))
        let sessions = MemorySessions()
        sessions.value = SavedSession(token: "art_sk_cached", email: "artist@example.com", expiresAt: .distantFuture, kind: .artistKey, owner: owner)

        let api = StubAPI(owner: owner, collection: Destination(address: collection.address, name: "Unsupported", chain_id: 1))
        let model = AppModel(api: api, sessions: sessions, drafts: drafts)
        await model.restore()
        XCTAssertTrue(model.isAuthenticated)

        await model.refreshAccountInBackground()
        XCTAssertFalse(model.isAuthenticated)
        XCTAssertNil(drafts.loadAccount())
        XCTAssertNotNil(model.error)
    }

    @MainActor func testRefreshingFirstPagePreservesPreviouslyCachedOlderPages() async throws {
        let (model, api) = try makeModel()
        let drafts = model.drafts
        let page1Moment = TimelineResponse.Moment(
            momentID: "m-1",
            address: collection.address,
            token_id: "1",
            uri: "ar://m1",
            metadata: .init(name: "Page 1", image: "ar://img1")
        )
        let page2Moment = TimelineResponse.Moment(
            momentID: "m-2",
            address: collection.address,
            token_id: "2",
            uri: "ar://m2",
            metadata: .init(name: "Page 2", image: "ar://img2")
        )
        let page3Moment = TimelineResponse.Moment(
            momentID: "m-3",
            address: collection.address,
            token_id: "3",
            uri: "ar://m3",
            metadata: .init(name: "Page 3", image: "ar://img3")
        )
        drafts.savePosts([page1Moment, page2Moment, page3Moment], for: owner)
        api.timelinePages = [1: [page1Moment], 2: [page2Moment]]
        api.timelineTotalPages = 3

        await model.loadPosts(reset: true)
        XCTAssertEqual(model.posts.map(\.id), ["m-1"])
        XCTAssertEqual(drafts.loadPosts(for: owner).map(\.id), ["m-1", "m-2", "m-3"])

        await model.loadPosts(reset: false)
        XCTAssertEqual(model.posts.map(\.id), ["m-1", "m-2"])
        XCTAssertEqual(drafts.loadPosts(for: owner).map(\.id), ["m-1", "m-2", "m-3"])
    }
}

private final class RetryStubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Data, URLResponse))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let handler = Self.handler else { throw URLError(.unknown) }
            let (data, response) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}
}

final class MemorySessions: SessionStoring {
    var value: SavedSession?
    var saveFailure: Error?
    func load() throws -> SavedSession? { value }
    func save(_ session: SavedSession) throws { if let saveFailure { throw saveFailure }; value = session }
    func clear() throws { value = nil }
}

final class StubAPI: InProcessServing {
    var owner: String
    let collection: Destination
    var creates = 0; var uploads = 0
    var uploadedObjects: [(object: String, contentType: String, data: Data)] = []
    var createdRequests: [CreateMomentRequest] = []
    var failCreate = false; var failMetadataOnce = false
    var identityError: Error?
    var timelineError: Error?
    var reconciled: Publication?
    init(owner: String, collection: Destination) { self.owner = owner; self.collection = collection }
    func sendCode(email: String) async throws { }
    func login(email: String, code: String) async throws -> LoginResponse { throw AppError.message("Not used by publication tests") }
    func identity(token: APICredential) async throws -> Identity {
        if let identityError { throw identityError }
        return Identity(artistAddress: owner, profile: .init(username: "Local test"))
    }
    func destination(token: APICredential) async throws -> Destination { collection }
    func upload(data: Data, object: String, contentType: String) async throws -> String {
        uploads += 1
        uploadedObjects.append((object, contentType, data))
        if contentType == "application/json" && failMetadataOnce { failMetadataOnce = false; throw URLError(.notConnectedToInternet) }
        return "https://example.invalid/\(object)"
    }
    func simulate(_ request: CreateMomentRequest, token: APICredential) async throws { }
    func create(_ request: CreateMomentRequest, token: APICredential) async throws -> Publication {
        creates += 1
        createdRequests.append(request)
        if failCreate { throw URLError(.timedOut) }
        return Publication(contractAddress: collection.address, tokenId: "7", hash: "0xtest", chainId: 8453)
    }
    func reconcile(_ draft: Draft, token: APICredential) async throws -> Publication? { reconciled }
    var timelinePages: [Int: [TimelineResponse.Moment]] = [:]
    var timelineTotalPages = 0
    var failTimeline = false
    var timelineRequests: [(artist: String, page: Int, limit: Int)] = []
    func timeline(artist: String, page: Int, limit: Int, token: APICredential) async throws -> TimelineResponse {
        timelineRequests.append((artist, page, limit))
        if let timelineError { throw timelineError }
        if failTimeline { throw AppError.message("Timeline unavailable.") }
        return TimelineResponse(moments: timelinePages[page] ?? [], pagination: .init(page: page, limit: limit, total_pages: timelineTotalPages))
    }
}
