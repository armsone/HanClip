import AVFoundation
import CoreImage
import CoreLocation
import OSLog
import Photos
import UIKit

struct HanClipMovieMetadata: Codable, Sendable {
    static let payloadPrefix = "HANCLIP_METADATA:"

    let shootingStartAt: Date?
    let shootingEndAt: Date?
    let latitude: Double?
    let longitude: Double?
    let locationName: String?
    let routeLocationNames: [String]?

    var location: CLLocation? {
        guard let latitude, let longitude else { return nil }
        return CLLocation(latitude: latitude, longitude: longitude)
    }

    func avMetadataItems() -> [AVMetadataItem] {
        var items: [AVMetadataItem] = []
        if let payload = try? JSONEncoder.hanClip.encode(self),
           let payloadText = String(data: payload, encoding: .utf8) {
            let item = AVMutableMetadataItem()
            item.identifier = .commonIdentifierDescription
            item.value = (Self.payloadPrefix + payloadText) as NSString
            item.dataType = kCMMetadataBaseDataType_UTF8 as String
            items.append(item)
        }

        if let latitude, let longitude {
            let item = AVMutableMetadataItem()
            item.identifier = .quickTimeMetadataLocationISO6709
            item.value = String(
                format: "%+.5f%+.5f/",
                latitude,
                longitude
            ) as NSString
            item.dataType = kCMMetadataDataType_QuickTimeMetadataLocation_ISO6709 as String
            items.append(item)
        }
        return items
    }

    static func decode(from metadata: [AVMetadataItem]) async -> Self? {
        let descriptions = AVMetadataItem.metadataItems(
            from: metadata,
            filteredByIdentifier: .commonIdentifierDescription
        )
        for item in descriptions {
            guard let value = try? await item.load(.stringValue),
                  value.hasPrefix(payloadPrefix),
                  let data = String(value.dropFirst(payloadPrefix.count))
                    .data(using: .utf8),
                  let decoded = try? JSONDecoder.hanClip.decode(Self.self, from: data)
            else { continue }
            return decoded
        }
        return nil
    }
}

private extension JSONEncoder {
    static var hanClip: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

private extension JSONDecoder {
    static var hanClip: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

final class VideoComposer {
    private struct RecoveredIntermediate {
        let item: ClipItem
        let cleanupURLs: [URL]
    }

    private let logger = Logger(
        subsystem: "com.hanclip.app",
        category: "VideoComposer"
    )
    private let frameRate: Int32 = 30
    private static let maximumItemsPerComposition = 120

    static func progressWatermarkOverlayImage(
        renderSize requestedRenderSize: CGSize,
        settings: WatermarkSettings
    ) -> UIImage? {
        guard settings.shouldRender else { return nil }

        let renderSize = codecSafeRenderSize(requestedRenderSize)
        let scale = max(1, min(renderSize.width, renderSize.height) / 390)
        let inset = 20 * scale
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false

        return UIGraphicsImageRenderer(
            size: renderSize,
            format: format
        ).image { _ in
            if settings.shouldRenderText {
                let textImage = textWatermarkImage(
                    text: settings.displayText,
                    fontName: settings.fontName,
                    textColor: UIColor(hexString: settings.textColorHex)
                        ?? .white,
                    shadowOpacity: settings.shadowOpacity,
                    shadowColor: UIColor(hexString: settings.shadowColorHex)
                        ?? .black,
                    position: settings.position,
                    lineSpacingScale: settings.lineSpacingScale,
                    fontSize: settings.fontSize,
                    renderSize: renderSize
                )
                textImage.draw(
                    at: progressWatermarkOrigin(
                        watermarkSize: textImage.size,
                        renderSize: renderSize,
                        position: settings.position,
                        inset: inset
                    )
                )
            }

            if settings.logoEnabled {
                let logoImage = copyrightWatermarkImage(
                    settings: settings,
                    renderSize: renderSize
                )
                logoImage.draw(
                    at: progressWatermarkOrigin(
                        watermarkSize: logoImage.size,
                        renderSize: renderSize,
                        position: settings.copyrightPosition,
                        inset: inset
                    )
                )
            }
        }
    }

    private static func progressWatermarkOrigin(
        watermarkSize: CGSize,
        renderSize: CGSize,
        position: WatermarkPosition,
        inset: CGFloat
    ) -> CGPoint {
        let availableWidth = max(
            0,
            renderSize.width - watermarkSize.width - inset * 2
        )
        let availableHeight = max(
            0,
            renderSize.height - watermarkSize.height - inset * 2
        )
        return CGPoint(
            x: inset + availableWidth * CGFloat(position.horizontalFraction),
            y: inset
                + availableHeight * CGFloat(position.verticalFractionFromTop)
        )
    }

    func compose(
        items: [ClipItem],
        renderSize requestedRenderSize: CGSize,
        watermarkSettings: WatermarkSettings = .stored(),
        backgroundMusicSettings: BackgroundMusicSettings = .empty,
        movieMetadata: HanClipMovieMetadata? = nil,
        progressHandler: @escaping @Sendable (Double) async -> Void
    ) async throws -> URL {
        guard !items.isEmpty else {
            throw MediaError.exportFailed("선택된 사진이 없습니다.")
        }
        if items.count > Self.maximumItemsPerComposition {
            return try await composeLargeProject(
                items: items,
                renderSize: requestedRenderSize,
                watermarkSettings: watermarkSettings,
                backgroundMusicSettings: backgroundMusicSettings,
                movieMetadata: movieMetadata,
                progressHandler: progressHandler
            )
        }
        let renderSize = Self.codecSafeRenderSize(requestedRenderSize)
        logger.info(
            "영상 생성 시작: 요청 \(Int(requestedRenderSize.width))x\(Int(requestedRenderSize.height)), 출력 \(Int(renderSize.width))x\(Int(renderSize.height)), 클립 \(items.count)개"
        )

        let composition = AVMutableComposition()
        guard let compositionVideoTrack = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw MediaError.videoTrackUnavailable
        }
        var compositionAudioTrack: AVMutableCompositionTrack?

        var cursor = CMTime.zero
        var instructions: [AVMutableVideoCompositionInstruction] = []
        var temporaryFiles: [URL] = []

        defer {
            for url in temporaryFiles {
                try? FileManager.default.removeItem(at: url)
            }
        }

        await progressHandler(0)

        for (itemIndex, item) in items.enumerated() {
            try Task.checkCancellation()
            let resolved = try await resolveSource(
                for: item,
                renderSize: renderSize
            ) { itemProgress in
                let completedItems = Double(itemIndex)
                let overallProgress = (
                    completedItems + itemProgress
                ) / Double(items.count)
                await progressHandler(overallProgress * 0.82)
            }
            if resolved.isTemporary {
                temporaryFiles.append(resolved.url)
            }
            let asset = AVURLAsset(url: resolved.url)
            guard let sourceVideoTrack = try await asset.loadTracks(
                withMediaType: .video
            ).first else {
                throw MediaError.videoTrackUnavailable
            }

            let sourceAudioTrack = try await asset.loadTracks(
                withMediaType: .audio
            ).first
            let sourceDuration = try await asset.load(.duration)
            let sourceSeconds = max(0, sourceDuration.seconds)
            guard sourceSeconds.isFinite, sourceSeconds > 0 else {
                throw MediaError.exportFailed(
                    "\(itemIndex + 1)번째 클립의 원본 길이를 읽을 수 없습니다."
                )
            }
            var requestedDuration = CMTime(
                seconds: min(sourceSeconds, max(0.1, item.duration)),
                preferredTimescale: 600
            )

            if item.mediaKind == .video
                || (item.isLivePhoto && item.livePhotoMode == .motion) {
                let requestedSeconds = min(
                    sourceSeconds,
                    max(0.1, item.duration)
                )
                let sourceStartSeconds = min(
                    max(0, item.trimStart),
                    max(0, sourceSeconds - requestedSeconds)
                )
                let sourceStart = CMTime(
                    seconds: sourceStartSeconds,
                    preferredTimescale: 600
                )
                requestedDuration = CMTime(
                    seconds: requestedSeconds,
                    preferredTimescale: 600
                )
                let sourceRange = CMTimeRange(
                    start: sourceStart,
                    duration: requestedDuration
                )
                do {
                    try compositionVideoTrack.insertTimeRange(
                        sourceRange,
                        of: sourceVideoTrack,
                        at: cursor
                    )
                } catch {
                    throw MediaError.exportFailed(
                        "\(itemIndex + 1)번째 영상 구간을 붙일 수 없습니다. "
                            + "시작 \(Self.timeText(sourceStartSeconds)), "
                            + "길이 \(Self.timeText(requestedSeconds))"
                    )
                }
                if let sourceAudioTrack {
                    if compositionAudioTrack == nil {
                        compositionAudioTrack = composition.addMutableTrack(
                            withMediaType: .audio,
                            preferredTrackID: kCMPersistentTrackID_Invalid
                        )
                    }
                    try? compositionAudioTrack?.insertTimeRange(
                        sourceRange,
                        of: sourceAudioTrack,
                        at: cursor
                    )
                }
            } else {
                var inserted = CMTime.zero
                while CMTimeCompare(inserted, requestedDuration) < 0 {
                    let remaining = CMTimeSubtract(requestedDuration, inserted)
                    let partDuration = CMTimeMinimum(sourceDuration, remaining)
                    let sourceRange = CMTimeRange(
                        start: .zero,
                        duration: partDuration
                    )
                    let insertionTime = CMTimeAdd(cursor, inserted)

                    do {
                        try compositionVideoTrack.insertTimeRange(
                            sourceRange,
                            of: sourceVideoTrack,
                            at: insertionTime
                        )
                    } catch {
                        throw MediaError.exportFailed(
                            "\(itemIndex + 1)번째 사진 구간을 붙일 수 없습니다."
                        )
                    }

                    if let sourceAudioTrack {
                        if compositionAudioTrack == nil {
                            compositionAudioTrack = composition.addMutableTrack(
                                withMediaType: .audio,
                                preferredTrackID: kCMPersistentTrackID_Invalid
                            )
                        }
                        try? compositionAudioTrack?.insertTimeRange(
                            sourceRange,
                            of: sourceAudioTrack,
                            at: insertionTime
                        )
                    }
                    inserted = CMTimeAdd(inserted, partDuration)
                }
            }

            let naturalSize = try await sourceVideoTrack.load(.naturalSize)
            let preferredTransform = try await sourceVideoTrack.load(
                .preferredTransform
            )

            let layerInstruction = AVMutableVideoCompositionLayerInstruction(
                assetTrack: compositionVideoTrack
            )
            let fittedTransform = Self.aspectFillTransform(
                naturalSize: naturalSize,
                preferredTransform: preferredTransform,
                renderSize: renderSize
            )
            let itemTimeRange = CMTimeRange(
                start: cursor,
                duration: requestedDuration
            )

            layerInstruction.setTransform(fittedTransform, at: cursor)

            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = itemTimeRange
            instruction.layerInstructions = [layerInstruction]
            instructions.append(instruction)
            cursor = CMTimeAdd(cursor, requestedDuration)
            await progressHandler(
                Double(itemIndex + 1) / Double(items.count) * 0.82
            )
        }

        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = renderSize
        videoComposition.frameDuration = CMTime(
            value: 1,
            timescale: frameRate
        )
        videoComposition.instructions = instructions

        let audioMix = try await configureBackgroundMusic(
            backgroundMusicSettings,
            in: composition,
            originalAudioTrack: compositionAudioTrack,
            totalDuration: cursor
        )

        let finalOutputURL = Self.renderedOutputURL()
        let outputURL = watermarkSettings.shouldRender
            ? FileManager.default.temporaryDirectory
                .appendingPathComponent("HanClip-\(UUID().uuidString)")
                .appendingPathExtension("mp4")
            : finalOutputURL
        try? FileManager.default.removeItem(at: outputURL)

        guard let exporter = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetHighestQuality
        ) else {
            throw MediaError.exportFailed("내보내기 세션을 만들 수 없습니다.")
        }

        exporter.outputURL = outputURL
        exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = true
        exporter.videoComposition = videoComposition
        exporter.audioMix = audioMix
        exporter.metadata = movieMetadata?.avMetadataItems()
        exporter.timeRange = CMTimeRange(start: .zero, duration: cursor)
        logger.info("내보내기 시작: 사진 랜덤 줌인·줌아웃 합성 적용")
        await progressHandler(0.86)
        try Task.checkCancellation()
        try await export(
            exporter,
            cancellationSession: ExportSessionReference(exporter)
        ) { exportProgress in
            await progressHandler(0.86 + exportProgress * 0.10)
        }

        try Task.checkCancellation()
        guard exporter.status == .completed else {
            let error = exporter.error as NSError?
            logger.error(
                "내보내기 실패: 상태 \(exporter.status.rawValue), 도메인 \(error?.domain ?? "없음", privacy: .public), 코드 \(error?.code ?? 0), 내용 \(error?.localizedDescription ?? "알 수 없는 오류", privacy: .public)"
            )
            if exporter.status == .cancelled || Task.isCancelled {
                throw CancellationError()
            }
            if let error, Self.isNonRecoverableJobError(error) {
                throw error
            }
            throw MediaError.exportFailed(
                error?.localizedDescription ?? "알 수 없는 오류"
            )
        }
        await progressHandler(0.96)
        guard watermarkSettings.shouldRender else {
            try await validateOutputDuration(
                at: outputURL,
                expectedDuration: cursor
            )
            await progressHandler(1)
            logger.info("영상 생성 완료")
            return outputURL
        }
        try? FileManager.default.removeItem(at: finalOutputURL)
        let watermarkedOutput = try await addTextWatermark(
            to: outputURL,
            outputURL: finalOutputURL,
            renderSize: renderSize,
            settings: watermarkSettings,
            expectedDuration: cursor,
            movieMetadata: movieMetadata
        ) { watermarkProgress in
            await progressHandler(0.96 + watermarkProgress * 0.04)
        }
        try? FileManager.default.removeItem(at: outputURL)
        try await validateOutputDuration(
            at: watermarkedOutput,
            expectedDuration: cursor
        )
        await progressHandler(1)
        logger.info("영상 생성 완료")
        return watermarkedOutput
    }

    private func composeLargeProject(
        items: [ClipItem],
        renderSize: CGSize,
        watermarkSettings: WatermarkSettings,
        backgroundMusicSettings: BackgroundMusicSettings,
        movieMetadata: HanClipMovieMetadata?,
        progressHandler: @escaping @Sendable (Double) async -> Void
    ) async throws -> URL {
        let chunkSize = Self.maximumItemsPerComposition
        let chunkCount = Int(ceil(Double(items.count) / Double(chunkSize)))
        logger.info(
            "대형 프로젝트 분할 합성 시작: 클립 \(items.count)개, 중간 영상 \(chunkCount)개"
        )

        var intermediateURLs: [URL] = []
        defer {
            for url in intermediateURLs {
                try? FileManager.default.removeItem(at: url)
            }
        }

        var intermediateItems: [ClipItem] = []
        var disabledWatermark = watermarkSettings
        disabledWatermark.isEnabled = false
        disabledWatermark.logoEnabled = false

        for chunkIndex in 0..<chunkCount {
            try Task.checkCancellation()
            let startIndex = chunkIndex * chunkSize
            let endIndex = min(items.count, startIndex + chunkSize)
            let chunkItems = Array(items[startIndex..<endIndex])
            let phaseStart = Double(chunkIndex) / Double(chunkCount) * 0.78
            let phaseLength = 0.78 / Double(chunkCount)

            logger.info(
                "중간 영상 생성: \(startIndex + 1)~\(endIndex)번째 미디어"
            )
            let generatedURL: URL
            do {
                generatedURL = try await compose(
                    items: chunkItems,
                    renderSize: renderSize,
                    watermarkSettings: disabledWatermark,
                    backgroundMusicSettings: .empty,
                    movieMetadata: nil
                ) { chunkProgress in
                    await progressHandler(
                        phaseStart + chunkProgress * phaseLength
                    )
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Self.isNonRecoverableJobError(error) {
                    throw error
                }
                logger.error(
                    "중간 영상 실패: \(startIndex + 1)~\(endIndex)번째, \(error.localizedDescription, privacy: .public)"
                )
                let recovered = try await recoverFailedGroup(
                    items: chunkItems,
                    originalStartIndex: startIndex,
                    renderSize: renderSize,
                    disabledWatermark: disabledWatermark
                ) { recoveryProgress in
                    await progressHandler(
                        phaseStart + recoveryProgress * phaseLength
                    )
                }
                intermediateItems.append(contentsOf: recovered.map(\.item))
                intermediateURLs.append(
                    contentsOf: recovered.flatMap(\.cleanupURLs)
                )
                await progressHandler(phaseStart + phaseLength)
                continue
            }

            let intermediateURL = FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    "HanClip-Chunk-\(chunkIndex + 1)-\(UUID().uuidString)"
                )
                .appendingPathExtension("mp4")
            try? FileManager.default.removeItem(at: intermediateURL)
            do {
                try FileManager.default.moveItem(
                    at: generatedURL,
                    to: intermediateURL
                )
            } catch {
                throw MediaError.exportFailed(
                    "\(chunkIndex + 1)번째 중간 영상을 보관할 수 없습니다."
                )
            }
            intermediateURLs.append(intermediateURL)

            let asset = AVURLAsset(url: intermediateURL)
            let duration = try await asset.load(.duration).seconds
            guard duration.isFinite, duration > 0 else {
                throw MediaError.exportFailed(
                    "\(chunkIndex + 1)번째 중간 영상의 길이를 읽을 수 없습니다."
                )
            }
            intermediateItems.append(
                ClipItem(
                    source: .videoFile(intermediateURL),
                    thumbnail: chunkItems[0].thumbnail,
                    duration: duration,
                    mediaKind: .video,
                    sourceDuration: duration,
                    sourcePixelSize: renderSize
                )
            )
        }

        try Task.checkCancellation()
        logger.info(
            "중간 영상 결합 시작: \(intermediateItems.count)개"
        )
        do {
            return try await compose(
                items: intermediateItems,
                renderSize: renderSize,
                watermarkSettings: watermarkSettings,
                backgroundMusicSettings: backgroundMusicSettings,
                movieMetadata: movieMetadata
            ) { finalProgress in
                await progressHandler(0.78 + finalProgress * 0.22)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Self.isNonRecoverableJobError(error) {
                throw error
            }
            logger.error(
                "중간 영상 결합 실패: \(error.localizedDescription, privacy: .public)"
            )
            throw MediaError.exportFailed(
                "중간 영상을 결합하는 중 오류가 발생했습니다. "
                    + error.localizedDescription
            )
        }
    }

    private static func isNonRecoverableJobError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain {
            if nsError.code == NSUserCancelledError { return true }
            if nsError.code == CocoaError.fileWriteOutOfSpace.rawValue { return true }
            if nsError.code == CocoaError.fileReadNoPermission.rawValue
                || nsError.code == CocoaError.fileWriteNoPermission.rawValue { return true }
        }
        if nsError.domain == NSPOSIXErrorDomain {
            if nsError.code == Int(POSIXError.ENOSPC.rawValue)
                || nsError.code == Int(POSIXError.EDQUOT.rawValue)
                || nsError.code == Int(POSIXError.EACCES.rawValue)
                || nsError.code == Int(POSIXError.EPERM.rawValue)
                || nsError.code == Int(POSIXError.ENOMEM.rawValue) {
                return true
            }
        }
        if nsError.domain == AVFoundationErrorDomain {
            if nsError.code == AVError.operationCancelled.rawValue { return true }
            if nsError.code == AVError.diskFull.rawValue { return true }
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            if isNonRecoverableJobError(underlying) { return true }
        }
        return false
    }

    private func recoverFailedGroup(
        items: [ClipItem],
        originalStartIndex: Int,
        renderSize: CGSize,
        disabledWatermark: WatermarkSettings,
        progressHandler: @escaping @Sendable (Double) async -> Void
    ) async throws -> [RecoveredIntermediate] {
        try Task.checkCancellation()
        do {
            let generatedURL = try await compose(
                items: items,
                renderSize: renderSize,
                watermarkSettings: disabledWatermark,
                backgroundMusicSettings: .empty
            ) { subProgress in
                await progressHandler(subProgress)
            }
            let result = try await storeRecoveredIntermediate(
                generatedURL: generatedURL,
                thumbnail: items[0].thumbnail,
                renderSize: renderSize,
                label: "\(originalStartIndex + 1)-\(items.count)"
            )
            return [result]
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Self.isNonRecoverableJobError(error) {
                throw error
            }
            guard items.count == 1 else {
                let leftCount = items.count / 2
                let leftItems = Array(items[..<leftCount])
                let rightItems = Array(items[leftCount...])
                logger.info(
                    "디코딩 실패 구간 재분할: \(originalStartIndex + 1)~\(originalStartIndex + items.count)번째"
                )
                let leftScale = Double(leftCount) / Double(items.count)
                let left = try await recoverFailedGroup(
                    items: leftItems,
                    originalStartIndex: originalStartIndex,
                    renderSize: renderSize,
                    disabledWatermark: disabledWatermark
                ) { leftProgress in
                    await progressHandler(leftProgress * leftScale)
                }
                let right = try await recoverFailedGroup(
                    items: rightItems,
                    originalStartIndex: originalStartIndex + leftCount,
                    renderSize: renderSize,
                    disabledWatermark: disabledWatermark
                ) { rightProgress in
                    await progressHandler(leftScale + rightProgress * (1.0 - leftScale))
                }
                return left + right
            }

            let mediaNumber = originalStartIndex + 1
            logger.error(
                "\(mediaNumber)번째 미디어 디코딩 실패. 정지 화면으로 복구합니다: \(error.localizedDescription, privacy: .public)"
            )
            return [
                try await recoverUndecodableItemAsStill(
                    items[0],
                    mediaNumber: mediaNumber,
                    renderSize: renderSize,
                    disabledWatermark: disabledWatermark,
                    progressHandler: progressHandler
                )
            ]
        }
    }

    private func recoverUndecodableItemAsStill(
        _ item: ClipItem,
        mediaNumber: Int,
        renderSize: CGSize,
        disabledWatermark: WatermarkSettings,
        progressHandler: @escaping @Sendable (Double) async -> Void
    ) async throws -> RecoveredIntermediate {
        let imageURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "HanClip-Recovered-\(mediaNumber)-\(UUID().uuidString)"
            )
            .appendingPathExtension("jpg")
        guard let imageData = item.thumbnail.jpegData(
            compressionQuality: 0.95
        ) else {
            throw MediaError.exportFailed(
                "\(mediaNumber)번째 미디어의 대체 화면을 만들 수 없습니다."
            )
        }
        do {
            try imageData.write(to: imageURL, options: .atomic)
            let fallbackItem = ClipItem(
                source: .imageFile(imageURL),
                thumbnail: item.thumbnail,
                duration: max(0.1, item.duration),
                mediaKind: .photo,
                sourcePixelSize: item.sourcePixelSize
            )
            let generatedURL = try await compose(
                items: [fallbackItem],
                renderSize: renderSize,
                watermarkSettings: disabledWatermark,
                backgroundMusicSettings: .empty
            ) { stillProgress in
                await progressHandler(stillProgress)
            }
            return try await storeRecoveredIntermediate(
                generatedURL: generatedURL,
                thumbnail: item.thumbnail,
                renderSize: renderSize,
                label: "fallback-\(mediaNumber)",
                extraCleanupURLs: [imageURL]
            )
        } catch {
            try? FileManager.default.removeItem(at: imageURL)
            if Self.isNonRecoverableJobError(error) {
                throw error
            }
            throw MediaError.exportFailed(
                "\(mediaNumber)번째 미디어를 정지 화면으로도 복구할 수 없습니다. "
                    + error.localizedDescription
            )
        }
    }

    private func storeRecoveredIntermediate(
        generatedURL: URL,
        thumbnail: UIImage,
        renderSize: CGSize,
        label: String,
        extraCleanupURLs: [URL] = []
    ) async throws -> RecoveredIntermediate {
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "HanClip-RecoveredChunk-\(label)-\(UUID().uuidString)"
            )
            .appendingPathExtension("mp4")
        try? FileManager.default.removeItem(at: outputURL)
        do {
            try FileManager.default.moveItem(
                at: generatedURL,
                to: outputURL
            )
            let duration = try await AVURLAsset(url: outputURL)
                .load(.duration).seconds
            guard duration.isFinite, duration > 0 else {
                throw MediaError.exportFailed(
                    "복구 영상의 길이를 읽을 수 없습니다."
                )
            }
            return RecoveredIntermediate(
                item: ClipItem(
                    source: .videoFile(outputURL),
                    thumbnail: thumbnail,
                    duration: duration,
                    mediaKind: .video,
                    sourceDuration: duration,
                    sourcePixelSize: renderSize
                ),
                cleanupURLs: [outputURL] + extraCleanupURLs
            )
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            for url in extraCleanupURLs {
                try? FileManager.default.removeItem(at: url)
            }
            throw error
        }
    }

    private func configureBackgroundMusic(
        _ settings: BackgroundMusicSettings,
        in composition: AVMutableComposition,
        originalAudioTrack: AVMutableCompositionTrack?,
        totalDuration: CMTime
    ) async throws -> AVAudioMix? {
        var inputParameters: [AVMutableAudioMixInputParameters] = []

        if let originalAudioTrack {
            let originalParameters = AVMutableAudioMixInputParameters(
                track: originalAudioTrack
            )
            originalParameters.setVolume(
                Float(Self.clampedVolume(settings.originalAudioVolume)),
                at: .zero
            )
            inputParameters.append(originalParameters)
        }

        guard settings.shouldRender,
              let musicURL = settings.fileURL,
              let musicTrack = composition.addMutableTrack(
                withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid
              )
        else {
            guard !inputParameters.isEmpty else { return nil }
            let audioMix = AVMutableAudioMix()
            audioMix.inputParameters = inputParameters
            return audioMix
        }

        let asset = AVURLAsset(url: musicURL)
        guard let sourceTrack = try await asset.loadTracks(
            withMediaType: .audio
        ).first else {
            throw MediaError.exportFailed("음악 파일에서 소리를 읽을 수 없습니다.")
        }

        let sourceDuration = try await asset.load(.duration)
        guard sourceDuration.seconds.isFinite,
              CMTimeCompare(sourceDuration, .zero) > 0
        else {
            throw MediaError.exportFailed("음악 길이를 읽을 수 없습니다.")
        }

        var inserted = CMTime.zero
        repeat {
            let remaining = CMTimeSubtract(totalDuration, inserted)
            guard CMTimeCompare(remaining, .zero) > 0 else { break }
            let partDuration = CMTimeMinimum(sourceDuration, remaining)
            try musicTrack.insertTimeRange(
                CMTimeRange(start: .zero, duration: partDuration),
                of: sourceTrack,
                at: inserted
            )
            inserted = CMTimeAdd(inserted, partDuration)
        } while settings.loopsToFillVideo
            && CMTimeCompare(inserted, totalDuration) < 0

        let musicParameters = AVMutableAudioMixInputParameters(
            track: musicTrack
        )
        Self.configureMusicVolume(
            musicParameters,
            settings: settings,
            totalDuration: totalDuration,
            originalAudioRanges: Self.originalAudioRanges(
                in: originalAudioTrack,
                totalDuration: totalDuration
            )
        )
        inputParameters.append(musicParameters)

        let audioMix = AVMutableAudioMix()
        audioMix.inputParameters = inputParameters
        return audioMix
    }

    private static func configureMusicVolume(
        _ parameters: AVMutableAudioMixInputParameters,
        settings: BackgroundMusicSettings,
        totalDuration: CMTime,
        originalAudioRanges: [Range<Double>]
    ) {
        let totalSeconds = max(0, totalDuration.seconds)
        let baseVolume = clampedVolume(settings.musicVolume)
        guard totalSeconds.isFinite, totalSeconds > 0 else {
            parameters.setVolume(Float(baseVolume), at: .zero)
            return
        }

        let fadeInSeconds = min(0.3, totalSeconds / 2)
        let fadeOutSeconds = min(1.0, totalSeconds / 2)
        let duckRanges = settings.automaticallyDucksForOriginalAudio
            ? originalAudioRanges
            : []
        let duckInSeconds = 0.15
        let duckOutSeconds = 0.25
        var controlPoints = [0.0, totalSeconds]

        if settings.fadeInEnabled, fadeInSeconds > 0 {
            controlPoints.append(fadeInSeconds)
        }
        if settings.fadeOutEnabled, fadeOutSeconds > 0 {
            controlPoints.append(max(0, totalSeconds - fadeOutSeconds))
        }
        for range in duckRanges {
            controlPoints.append(max(0, range.lowerBound - duckInSeconds))
            controlPoints.append(max(0, range.lowerBound))
            controlPoints.append(min(totalSeconds, range.upperBound))
            controlPoints.append(
                min(totalSeconds, range.upperBound + duckOutSeconds)
            )
        }
        controlPoints = Array(Set(controlPoints))
            .filter { $0.isFinite && $0 >= 0 && $0 <= totalSeconds }
            .sorted()

        parameters.setVolume(
            Float(
                musicVolume(
                    at: 0,
                    baseVolume: baseVolume,
                    settings: settings,
                    totalSeconds: totalSeconds,
                    fadeInSeconds: fadeInSeconds,
                    fadeOutSeconds: fadeOutSeconds,
                    duckRanges: duckRanges,
                    duckInSeconds: duckInSeconds,
                    duckOutSeconds: duckOutSeconds
                )
            ),
            at: .zero
        )

        for (startSeconds, endSeconds) in zip(
            controlPoints,
            controlPoints.dropFirst()
        ) where endSeconds > startSeconds {
            let start = CMTime(
                seconds: startSeconds,
                preferredTimescale: totalDuration.timescale
            )
            let duration = CMTime(
                seconds: endSeconds - startSeconds,
                preferredTimescale: totalDuration.timescale
            )
            parameters.setVolumeRamp(
                fromStartVolume: Float(
                    musicVolume(
                        at: startSeconds,
                        baseVolume: baseVolume,
                        settings: settings,
                        totalSeconds: totalSeconds,
                        fadeInSeconds: fadeInSeconds,
                        fadeOutSeconds: fadeOutSeconds,
                        duckRanges: duckRanges,
                        duckInSeconds: duckInSeconds,
                        duckOutSeconds: duckOutSeconds
                    )
                ),
                toEndVolume: Float(
                    musicVolume(
                        at: endSeconds,
                        baseVolume: baseVolume,
                        settings: settings,
                        totalSeconds: totalSeconds,
                        fadeInSeconds: fadeInSeconds,
                        fadeOutSeconds: fadeOutSeconds,
                        duckRanges: duckRanges,
                        duckInSeconds: duckInSeconds,
                        duckOutSeconds: duckOutSeconds
                    )
                ),
                timeRange: CMTimeRange(start: start, duration: duration)
            )
        }
    }

    private static func musicVolume(
        at seconds: Double,
        baseVolume: Double,
        settings: BackgroundMusicSettings,
        totalSeconds: Double,
        fadeInSeconds: Double,
        fadeOutSeconds: Double,
        duckRanges: [Range<Double>],
        duckInSeconds: Double,
        duckOutSeconds: Double
    ) -> Double {
        var level = baseVolume
        let duckedVolume = min(
            baseVolume,
            BackgroundMusicSettings.duckedMusicVolume
        )

        for range in duckRanges {
            if range.contains(seconds) {
                level = min(level, duckedVolume)
            } else if seconds < range.lowerBound,
                      seconds >= range.lowerBound - duckInSeconds,
                      duckInSeconds > 0 {
                let progress = (seconds - range.lowerBound + duckInSeconds)
                    / duckInSeconds
                level = min(
                    level,
                    baseVolume + (duckedVolume - baseVolume) * progress
                )
            } else if seconds >= range.upperBound,
                      seconds <= range.upperBound + duckOutSeconds,
                      duckOutSeconds > 0 {
                let progress = (seconds - range.upperBound) / duckOutSeconds
                level = min(
                    level,
                    duckedVolume + (baseVolume - duckedVolume) * progress
                )
            }
        }

        var fadeFactor = 1.0
        if settings.fadeInEnabled, fadeInSeconds > 0 {
            fadeFactor = min(fadeFactor, max(0, seconds / fadeInSeconds))
        }
        if settings.fadeOutEnabled, fadeOutSeconds > 0 {
            fadeFactor = min(
                fadeFactor,
                max(0, (totalSeconds - seconds) / fadeOutSeconds)
            )
        }
        return clampedVolume(level * fadeFactor)
    }

    private static func originalAudioRanges(
        in track: AVMutableCompositionTrack?,
        totalDuration: CMTime
    ) -> [Range<Double>] {
        guard let track else { return [] }
        let totalSeconds = totalDuration.seconds
        guard totalSeconds.isFinite, totalSeconds > 0 else { return [] }

        let ranges = track.segments.compactMap { segment -> Range<Double>? in
            guard !segment.isEmpty else { return nil }
            let target = segment.timeMapping.target
            let start = max(0, target.start.seconds)
            let end = min(totalSeconds, target.end.seconds)
            guard start.isFinite, end.isFinite, end > start else { return nil }
            return start..<end
        }
        .sorted { $0.lowerBound < $1.lowerBound }

        var merged: [Range<Double>] = []
        for range in ranges {
            if let last = merged.last,
               range.lowerBound <= last.upperBound + 0.40 {
                merged[merged.count - 1] = last.lowerBound..<max(
                    last.upperBound,
                    range.upperBound
                )
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    private func export(
        _ exporter: AVAssetExportSession,
        cancellationSession: ExportSessionReference,
        progressHandler: @escaping @Sendable (Double) async -> Void
    ) async throws {
        try await withTaskCancellationHandler {
            let exportTask = Task {
                await withCheckedContinuation { continuation in
                    exporter.exportAsynchronously {
                        continuation.resume()
                    }
                }
            }

            let stallLimit: TimeInterval = 180.0
            var lastObservedProgress = -1.0, accumulatedStallSeconds = 0.0
            var lastPollUptime = ProcessInfo.processInfo.systemUptime

            while exporter.status == .unknown
                || exporter.status == .waiting
                || exporter.status == .exporting {
                try Task.checkCancellation()
                let rawProgress = Double(exporter.progress)
                await progressHandler(min(0.99, max(0, rawProgress)))

                let now = ProcessInfo.processInfo.systemUptime
                let step = now - lastPollUptime
                lastPollUptime = now
                if step > 0 && step <= 2.0 { accumulatedStallSeconds += step }

                if rawProgress > lastObservedProgress + 0.0005 {
                    lastObservedProgress = rawProgress
                    accumulatedStallSeconds = 0.0
                } else if accumulatedStallSeconds > stallLimit {
                    logger.error(
                        "내보내기 진행 중단 감지: \(stallLimit, privacy: .public)초 동안 진행률 변화 없음"
                    )
                    cancellationSession.value.cancelExport()
                    exportTask.cancel()
                    throw MediaError.exportFailed("영상 내보내기 진행이 장시간 중단되었습니다.")
                }

                try await Task.sleep(for: .milliseconds(250))
            }

            try Task.checkCancellation()
            await exportTask.value
        } onCancel: {
            cancellationSession.value.cancelExport()
        }
    }

    private func addTextWatermark(
        to sourceURL: URL,
        outputURL: URL,
        renderSize: CGSize,
        settings: WatermarkSettings,
        expectedDuration: CMTime,
        movieMetadata: HanClipMovieMetadata?,
        progressHandler: @escaping @Sendable (Double) async -> Void
    ) async throws -> URL {
        let asset = AVURLAsset(url: sourceURL)
        let scale = max(1, min(renderSize.width, renderSize.height) / 390)
        let copyrightPosition = settings.copyrightPosition
        let inset = 20 * scale

        let copyrightWatermark = settings.logoEnabled
            ? CIImage(
                image: Self.copyrightWatermarkImage(
                    settings: settings,
                    renderSize: renderSize
                )
            )
            : nil

        let textWatermark = settings.shouldRenderText
            ? CIImage(
            image: Self.textWatermarkImage(
                text: settings.displayText,
                fontName: settings.fontName,
                textColor: UIColor(hexString: settings.textColorHex) ?? .white,
                shadowOpacity: settings.shadowOpacity,
                shadowColor: UIColor(hexString: settings.shadowColorHex)
                    ?? .black,
                position: settings.position,
                lineSpacingScale: settings.lineSpacingScale,
                fontSize: settings.fontSize,
                renderSize: renderSize
            )
           )
            : nil

        if settings.shouldRenderText {
            logger.info(
                "자막 렌더링: font=\(settings.fontName, privacy: .public), textColor=\(settings.textColorHex, privacy: .public), shadowColor=\(settings.shadowColorHex, privacy: .public), shadowOpacity=\(settings.shadowOpacity, privacy: .public)"
            )
        }

        let positionedTextWatermark = textWatermark.map {
            $0.transformed(
                    by: Self.watermarkTransform(
                        watermarkSize: $0.extent.size,
                        renderSize: renderSize,
                        position: settings.position,
                        inset: inset
                    )
                )
        }

        let positionedCopyrightWatermark = copyrightWatermark.map {
            $0.transformed(
                    by: Self.watermarkTransform(
                        watermarkSize: $0.extent.size,
                        renderSize: renderSize,
                        position: copyrightPosition,
                        inset: inset
                    )
                )
        }

        guard positionedTextWatermark != nil
                || positionedCopyrightWatermark != nil else {
            throw MediaError.exportFailed("합성할 표시를 만들 수 없습니다.")
        }

        let textWatermarkEnd = settings.includesEndingInfoCard
            ? CMTimeSubtract(
                expectedDuration,
                CMTime(
                    seconds: settings.endingInfoCardDuration,
                    preferredTimescale: 600
                )
            )
            : expectedDuration

        let videoComposition = AVMutableVideoComposition(
            asset: asset
        ) { request in
            let source = request.sourceImage
            var output = source
            if let positionedTextWatermark,
               CMTimeCompare(request.compositionTime, textWatermarkEnd) < 0 {
                output = positionedTextWatermark.composited(over: output)
            }
            if let positionedCopyrightWatermark {
                output = positionedCopyrightWatermark.composited(over: output)
            }
            request.finish(with: output.cropped(to: source.extent), context: nil)
        }
        videoComposition.renderSize = renderSize
        videoComposition.frameDuration = CMTime(
            value: 1,
            timescale: frameRate
        )

        guard let exporter = AVAssetExportSession(
            asset: asset,
            presetName: AVAssetExportPresetHighestQuality
        ) else {
            throw MediaError.exportFailed("워터마크 내보내기 세션을 만들 수 없습니다.")
        }
        exporter.outputURL = outputURL
        exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = true
        exporter.videoComposition = videoComposition
        exporter.metadata = movieMetadata?.avMetadataItems()
        exporter.timeRange = CMTimeRange(
            start: .zero,
            duration: expectedDuration
        )

        try await export(
            exporter,
            cancellationSession: ExportSessionReference(exporter)
        ) { exportProgress in
            await progressHandler(exportProgress)
        }

        guard exporter.status == .completed else {
            let error = exporter.error as NSError?
            logger.error(
                "워터마크 내보내기 실패: 상태 \(exporter.status.rawValue), 도메인 \(error?.domain ?? "없음", privacy: .public), 코드 \(error?.code ?? 0), 내용 \(error?.localizedDescription ?? "알 수 없는 오류", privacy: .public)"
            )
            if exporter.status == .cancelled || Task.isCancelled {
                throw CancellationError()
            }
            if let error, Self.isNonRecoverableJobError(error) {
                throw error
            }
            throw MediaError.exportFailed(
                error?.localizedDescription ?? "워터마크를 합성할 수 없습니다."
            )
        }

        return outputURL
    }

    private func validateOutputDuration(
        at url: URL,
        expectedDuration: CMTime
    ) async throws {
        let actualDuration = try await AVURLAsset(url: url).load(.duration)
        let expectedSeconds = expectedDuration.seconds
        let actualSeconds = actualDuration.seconds
        let tolerance = max(0.05, 1 / Double(frameRate))
        guard expectedSeconds.isFinite,
              actualSeconds.isFinite,
              abs(actualSeconds - expectedSeconds) <= tolerance
        else {
            throw MediaError.exportFailed(
                "예상 길이 \(Self.timeText(expectedSeconds))와 실제 길이 "
                    + "\(Self.timeText(actualSeconds))가 일치하지 않습니다."
            )
        }
        logger.info(
            "영상 길이 검증 완료: 예상 \(expectedSeconds, privacy: .public)초, 실제 \(actualSeconds, privacy: .public)초"
        )
    }

    private static func renderedOutputURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(renderedOutputFilename())
    }

    static func renderedOutputFilename(for date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyMMdd-HHmmss"
        return "\(formatter.string(from: date))-hanClip.mp4"
    }

    private func resolveSource(
        for item: ClipItem,
        renderSize: CGSize,
        progressHandler: @escaping @Sendable (Double) async -> Void
    ) async throws -> (
        url: URL,
        isTemporary: Bool,
        isNormalizedStill: Bool
    ) {
        if item.isLivePhoto, item.livePhotoMode == .motion {
            await progressHandler(0.20)
            switch item.source {
            case .photoAsset(let identifier):
                guard let asset = PhotoLibraryService.asset(
                    localIdentifier: identifier
                ) else {
                    throw MediaError.livePhotoVideoUnavailable
                }
                let result = (
                    try await PhotoLibraryService.exportPairedVideo(for: asset),
                    true,
                    false
                )
                await progressHandler(1)
                return result
            case .livePhotoFiles(_, let videoURL):
                await progressHandler(1)
                return (videoURL, false, false)
            case .videoFile(let url):
                await progressHandler(1)
                return (url, false, false)
            case .imageFile:
                break
            }
        }

        if case .videoFile(let url) = item.source {
            await progressHandler(1)
            return (url, false, false)
        }

        let image: UIImage
        switch item.source {
        case .photoAsset(let identifier):
            guard let asset = PhotoLibraryService.asset(
                localIdentifier: identifier
            ) else {
                throw MediaError.imageUnavailable
            }
            image = try await PhotoLibraryService.fullImage(for: asset)
        case .imageFile(let url):
            guard let loaded = UIImage(contentsOfFile: url.path) else {
                throw MediaError.imageUnavailable
            }
            image = loaded
        case .livePhotoFiles(let imageURL, _):
            guard let loaded = UIImage(contentsOfFile: imageURL.path) else {
                throw MediaError.imageUnavailable
            }
            image = loaded
        case .videoFile:
            throw MediaError.imageUnavailable
        }

        let url = try await makeStillVideo(
            image: image,
            duration: max(0.1, item.duration),
            renderSize: renderSize,
            appliesMotion: !item.usesStaticPhotoFrame,
            progressHandler: progressHandler
        )
        return (url, true, true)
    }

    private func makeStillVideo(
        image: UIImage,
        duration: Double,
        renderSize: CGSize,
        appliesMotion: Bool,
        progressHandler: @escaping @Sendable (Double) async -> Void
    ) async throws -> URL {
        let encodingTask = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let outputURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("HanClip-Still-\(UUID().uuidString)")
                .appendingPathExtension("mp4")

            let writer = try AVAssetWriter(
                outputURL: outputURL,
                fileType: .mp4
            )
            var isSuccess = false
            defer {
                if writer.status == .writing {
                    writer.cancelWriting()
                }
                if !isSuccess || Task.isCancelled {
                    try? FileManager.default.removeItem(at: outputURL)
                }
            }
            let settings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: Int(renderSize.width),
                AVVideoHeightKey: Int(renderSize.height),
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 6_000_000,
                    AVVideoProfileLevelKey:
                        AVVideoProfileLevelH264HighAutoLevel
                ]
            ]
            let input = AVAssetWriterInput(
                mediaType: .video,
                outputSettings: settings
            )
            input.expectsMediaDataInRealTime = false

            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String:
                    kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String:
                    Int(renderSize.width),
                kCVPixelBufferHeightKey as String:
                    Int(renderSize.height)
            ]
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: input,
                sourcePixelBufferAttributes: attributes
            )

            guard writer.canAdd(input) else {
                throw MediaError.exportFailed("사진 영상 트랙을 만들 수 없습니다.")
            }
            writer.add(input)
            writer.startWriting()
            writer.startSession(atSourceTime: .zero)

            guard let pool = adaptor.pixelBufferPool else {
                throw MediaError.exportFailed("영상 버퍼를 만들 수 없습니다.")
            }
            let fps: Int32 = 30
            let frameCount = max(1, Int(ceil(duration * Double(fps))))
            let zoomsIn = appliesMotion && Bool.random()
            let focalPoint = appliesMotion
                ? Self.randomFocalPoint(in: renderSize)
                : CGPoint(x: renderSize.width / 2, y: renderSize.height / 2)
            let progressInterval = max(1, frameCount / 100)

            for frame in 0..<frameCount {
                try Task.checkCancellation()
                var waitAttempts = 0
                while !input.isReadyForMoreMediaData {
                    try Task.checkCancellation()
                    if writer.status == .failed {
                        if let error = writer.error, Self.isNonRecoverableJobError(error) {
                            throw error
                        }
                        throw MediaError.exportFailed(
                            writer.error?.localizedDescription
                                ?? "사진 프레임 기록기가 실패했습니다."
                        )
                    }
                    if writer.status == .cancelled {
                        throw CancellationError()
                    }
                    if writer.status == .completed {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(2))
                    waitAttempts += 1
                    if waitAttempts > 15_000 {
                        throw MediaError.exportFailed("사진 프레임 기록기 응답 대기 시간이 초과되었습니다.")
                    }
                }
                var optionalBuffer: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(
                    nil,
                    pool,
                    &optionalBuffer
                )
                guard let pixelBuffer = optionalBuffer else {
                    throw MediaError.exportFailed(
                        "영상 프레임을 만들 수 없습니다."
                    )
                }

                let linearProgress = frameCount > 1
                    ? CGFloat(frame) / CGFloat(frameCount - 1)
                    : 1
                let easedProgress = linearProgress
                    * linearProgress
                    * (3 - 2 * linearProgress)
                let zoomProgress = zoomsIn
                    ? easedProgress
                    : 1 - easedProgress
                let zoomScale = appliesMotion
                    ? 1 + 0.10 * zoomProgress
                    : 1

                try Self.draw(
                    image: image,
                    into: pixelBuffer,
                    renderSize: renderSize,
                    zoomScale: zoomScale,
                    focalPoint: focalPoint
                )

                let time = CMTime(value: CMTimeValue(frame), timescale: fps)
                guard adaptor.append(pixelBuffer, withPresentationTime: time)
                else {
                    if let error = writer.error, Self.isNonRecoverableJobError(error) {
                        throw error
                    }
                    throw MediaError.exportFailed(
                        writer.error?.localizedDescription
                            ?? "사진 프레임을 기록할 수 없습니다."
                    )
                }
                if frame % progressInterval == 0
                    || frame == frameCount - 1 {
                    await progressHandler(
                        Double(frame + 1) / Double(frameCount)
                    )
                }
            }

            input.markAsFinished()
            await writer.finishWriting()

            guard writer.status == .completed else {
                if let error = writer.error, Self.isNonRecoverableJobError(error) {
                    throw error
                }
                throw MediaError.exportFailed(
                    writer.error?.localizedDescription
                        ?? "사진 영상을 완성할 수 없습니다."
                )
            }
            isSuccess = true
            return outputURL
        }

        return try await withTaskCancellationHandler {
            try await encodingTask.value
        } onCancel: {
            encodingTask.cancel()
        }
    }

    private static func draw(
        image: UIImage,
        into pixelBuffer: CVPixelBuffer,
        renderSize: CGSize,
        zoomScale: CGFloat,
        focalPoint: CGPoint
    ) throws {
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer),
              let context = CGContext(
                data: baseAddress,
                width: Int(renderSize.width),
                height: Int(renderSize.height),
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
                    | CGImageAlphaInfo.premultipliedFirst.rawValue
              ) else {
            throw MediaError.exportFailed("그래픽 버퍼를 열 수 없습니다.")
        }

        let scale = max(
            renderSize.width / image.size.width,
            renderSize.height / image.size.height
        )
        let drawSize = CGSize(
            width: image.size.width * scale,
            height: image.size.height * scale
        )
        let aspectFillRect = CGRect(
            x: (renderSize.width - drawSize.width) / 2,
            y: (renderSize.height - drawSize.height) / 2,
            width: drawSize.width,
            height: drawSize.height
        )
        let rect = CGRect(
            x: focalPoint.x
                + (aspectFillRect.minX - focalPoint.x) * zoomScale,
            y: focalPoint.y
                + (aspectFillRect.minY - focalPoint.y) * zoomScale,
            width: aspectFillRect.width * zoomScale,
            height: aspectFillRect.height * zoomScale
        )

        // CVPixelBuffer의 좌표계를 UIKit 좌표계로 한 번만 변환한 뒤
        // UIImage를 직접 그린다. UIImage.draw가 EXIF 방향까지 반영하므로
        // 사진이 영상에서 180도 회전하는 이중 변환을 방지한다.
        context.translateBy(x: 0, y: renderSize.height)
        context.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(context)
        defer { UIGraphicsPopContext() }

        UIColor.black.setFill()
        UIRectFill(CGRect(origin: .zero, size: renderSize))
        image.draw(in: rect)
    }

    private static func aspectFillTransform(
        naturalSize: CGSize,
        preferredTransform: CGAffineTransform,
        renderSize: CGSize
    ) -> CGAffineTransform {
        let originalRect = CGRect(origin: .zero, size: naturalSize)
        let orientedRect = originalRect.applying(preferredTransform)
        let orientedSize = CGSize(
            width: abs(orientedRect.width),
            height: abs(orientedRect.height)
        )
        let scale = max(
            renderSize.width / orientedSize.width,
            renderSize.height / orientedSize.height
        )
        let scaled = preferredTransform.concatenating(
            CGAffineTransform(scaleX: scale, y: scale)
        )
        let scaledRect = originalRect.applying(scaled)
        let translation = CGAffineTransform(
            translationX:
                (renderSize.width - scaledRect.width) / 2 - scaledRect.minX,
            y:
                (renderSize.height - scaledRect.height) / 2 - scaledRect.minY
        )
        return scaled.concatenating(translation)
    }

    private static func randomFocalPoint(in renderSize: CGSize) -> CGPoint {
        let horizontalPosition = CGFloat.random(in: 0.15...0.85)
        let verticalPosition = CGFloat.random(in: 0.15...0.85)
        return CGPoint(
            x: renderSize.width * horizontalPosition,
            y: renderSize.height * verticalPosition
        )
    }

    private static func codecSafeRenderSize(_ size: CGSize) -> CGSize {
        func aligned(_ value: CGFloat) -> CGFloat {
            let pixels = max(4, Int(value.rounded()))
            return CGFloat(max(4, pixels - pixels % 4))
        }

        return CGSize(
            width: aligned(size.width),
            height: aligned(size.height)
        )
    }

    private static func timeText(_ seconds: Double) -> String {
        String(format: "%.3f초", seconds)
    }

    private static func clampedVolume(_ volume: Double) -> Double {
        min(max(volume, 0), 1)
    }

    private static func watermarkTransform(
        watermarkSize: CGSize,
        renderSize: CGSize,
        position: WatermarkPosition,
        inset: CGFloat,
        yOffset: CGFloat = 0
    ) -> CGAffineTransform {
        let origin = watermarkOrigin(
            watermarkSize: watermarkSize,
            renderSize: renderSize,
            position: position,
            inset: inset
        )
        return CGAffineTransform(
            translationX: origin.x,
            y: origin.y + yOffset
        )
    }

    private static func watermarkOrigin(
        watermarkSize: CGSize,
        renderSize: CGSize,
        position: WatermarkPosition,
        inset: CGFloat
    ) -> CGPoint {
        let availableWidth = max(
            0,
            renderSize.width - watermarkSize.width - inset * 2
        )
        let availableHeight = max(
            0,
            renderSize.height - watermarkSize.height - inset * 2
        )
        let x = inset + availableWidth
            * CGFloat(position.horizontalFraction)
        let y = inset + availableHeight
            * CGFloat(1 - position.verticalFractionFromTop)

        return CGPoint(x: x, y: y)
    }

    private static func textWatermarkImage(
        text watermarkText: String,
        fontName: String,
        textColor: UIColor,
        shadowOpacity: Double,
        shadowColor: UIColor,
        position: WatermarkPosition,
        lineSpacingScale: Double,
        fontSize: WatermarkFontSize,
        renderSize: CGSize
    ) -> UIImage {
        let scale = max(1, min(renderSize.width, renderSize.height) / 390)
        let fontPointSize = 14 * scale * CGFloat(fontSize.multiplier)
        let text = watermarkText as NSString
        _ = FontRegistry.registerBundledCaptionFonts()
        let font = FontRegistry.resolvedUIFont(
            for: fontName,
            size: fontPointSize,
            weight: .bold
        )
        let normalizedShadowOpacity =
            WatermarkSettings.normalizedShadowOpacity(shadowOpacity)
        let shadowBlurRadius =
            normalizedShadowOpacity > 0 ? 2.4 * scale : 0
        let shadowOffset =
            normalizedShadowOpacity > 0
                ? CGSize(width: 1.0 * scale, height: 1.0 * scale)
                : CGSize.zero
        let textOutlineColor = shadowColor.withAlphaComponent(
            normalizedShadowOpacity
        )
        let textShadow = Self.watermarkShadow(
            enabled: normalizedShadowOpacity > 0,
            color: shadowColor.withAlphaComponent(
                normalizedShadowOpacity
            ),
            scale: scale,
            blurRadius: shadowBlurRadius,
            offset: shadowOffset
        )
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = Self.textAlignment(for: position)
        paragraphStyle.lineHeightMultiple = CGFloat(lineSpacingScale)
        let textAttributes: [NSAttributedString.Key: Any] = Self.textWatermarkAttributes(
            font: font,
            foregroundColor: textColor,
            shadow: textShadow,
            outlineColor: textOutlineColor,
            outlineWidth: 0,
            paragraphStyle: paragraphStyle
        )
        let shadowAttributes: [NSAttributedString.Key: Any] = Self.textWatermarkAttributes(
            font: font,
            foregroundColor: shadowColor.withAlphaComponent(
                normalizedShadowOpacity
            ),
            shadow: nil,
            outlineColor: shadowColor.withAlphaComponent(0),
            outlineWidth: 0,
            paragraphStyle: paragraphStyle
        )
        let maxTextWidth = renderSize.width * 0.70
        let textRectSize = text.boundingRect(
            with: CGSize(width: maxTextWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: textAttributes,
            context: nil
        ).integral.size
        let padding = max(
            3 * scale,
            shadowBlurRadius
                + max(abs(shadowOffset.width), abs(shadowOffset.height))
                + 4 * scale
        )
        let imageSize = CGSize(
            width: ceil(padding * 2 + textRectSize.width),
            height: ceil(padding * 2 + textRectSize.height)
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false

        let textRect = CGRect(
            x: padding,
            y: padding,
            width: textRectSize.width,
            height: textRectSize.height
        )
        let shadowLayer = normalizedShadowOpacity > 0
            ? UIGraphicsImageRenderer(size: imageSize, format: format).image { _ in
                text.draw(
                    in: textRect.offsetBy(
                        dx: shadowOffset.width,
                        dy: shadowOffset.height
                    ),
                    withAttributes: shadowAttributes
                )
            }
            : nil
        let blurredShadowLayer = shadowLayer.flatMap {
            Self.blurredWatermarkShadowImage(
                $0,
                blurRadius: shadowBlurRadius,
                size: imageSize
            )
        }

        return UIGraphicsImageRenderer(size: imageSize, format: format).image { _ in
            blurredShadowLayer?.draw(at: CGPoint.zero)
            if normalizedShadowOpacity > 0 {
                let outlineDistance = max(0.5 * scale, 0.5)
                for offset in Self.outerTextOutlineOffsets(
                    radius: outlineDistance
                ) {
                    text.draw(
                        in: textRect.offsetBy(dx: offset.x, dy: offset.y),
                        withAttributes: shadowAttributes
                    )
                }
            }
            text.draw(in: textRect, withAttributes: textAttributes)
        }
    }

    private static func outerTextOutlineOffsets(radius: CGFloat) -> [CGPoint] {
        [
            CGPoint(x: -radius, y: -radius),
            CGPoint(x: 0, y: -radius),
            CGPoint(x: radius, y: -radius),
            CGPoint(x: -radius, y: 0),
            CGPoint(x: radius, y: 0),
            CGPoint(x: -radius, y: radius),
            CGPoint(x: 0, y: radius),
            CGPoint(x: radius, y: radius)
        ]
    }

    private static func textAlignment(
        for position: WatermarkPosition
    ) -> NSTextAlignment {
        switch position.gridColumn {
        case 0, 1:
            return .left
        case 2:
            return .center
        default:
            return .right
        }
    }

    private static func blurredWatermarkShadowImage(
        _ image: UIImage,
        blurRadius: CGFloat,
        size: CGSize
    ) -> UIImage {
        guard blurRadius > 0,
              let input = CIImage(image: image)
        else { return image }

        let clamped = input.clampedToExtent()
        let blurred = clamped
            .applyingFilter(
                "CIGaussianBlur",
                parameters: [kCIInputRadiusKey: blurRadius]
            )
            .cropped(to: input.extent)
        let context = CIContext(options: nil)
        guard let cgImage = context.createCGImage(blurred, from: input.extent)
        else { return image }

        return UIImage(cgImage: cgImage, scale: image.scale, orientation: image.imageOrientation)
    }

    private static func copyrightWatermarkImage(
        settings: WatermarkSettings,
        renderSize: CGSize
    ) -> UIImage {
        guard settings.platform != .hanclip else {
            return Self.logoWatermarkImage(
                settings: settings,
                renderSize: renderSize
            )
        }

        let scale = max(1, min(renderSize.width, renderSize.height) / 390)
        let iconSize = 26 * scale
        let fontSize = 14 * scale
        let gap = 5 * scale
        let padding = 3 * scale
        let defaultText = settings.platform.title
        let textValue = settings.displayAddress.isEmpty
            ? defaultText
            : settings.displayAddress
        let text = textValue as NSString
        let font = UIFont.systemFont(ofSize: fontSize, weight: .semibold)
        let shadowOpacity = settings.copyrightShadowOpacity
        let shadowColor = UIColor(hexString: settings.copyrightShadowColorHex)
            ?? HanClipTheme.outputSecondaryUIColor
        let effectiveShadowColor = shadowColor.withAlphaComponent(
            shadowOpacity
        )
        let shadow = Self.watermarkShadow(
            enabled: shadowOpacity > 0,
            color: effectiveShadowColor,
            scale: scale
        )
        let textColor = UIColor(
            hexString: settings.copyrightTextColorHex
        ) ?? HanClipTheme.outputPrimaryUIColor
        let textOutlineColor = shadowColor.withAlphaComponent(
            0.5 * shadowOpacity
        )
        let textAttributes: [NSAttributedString.Key: Any] = Self.textWatermarkAttributes(
            font: font,
            foregroundColor: textColor,
            shadow: shadow,
            outlineColor: textOutlineColor
        )
        let textSize = text.size(
            withAttributes: textAttributes
        )
        let imageSize = CGSize(
            width: ceil(padding * 2 + iconSize + gap + textSize.width),
            height: ceil(padding * 2 + max(iconSize, textSize.height))
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false

        return UIGraphicsImageRenderer(
            size: imageSize,
            format: format
        ).image { _ in
            let iconRect = CGRect(
                x: padding,
                y: padding + (imageSize.height - padding * 2 - iconSize) / 2,
                width: iconSize,
                height: iconSize
            )
            let textRect = CGRect(
                x: iconRect.maxX + gap,
                y: padding
                    + (imageSize.height - padding * 2 - textSize.height) / 2,
                width: textSize.width,
                height: textSize.height
            )

            Self.drawWatermarkPlatformLogo(
                settings.platform,
                in: iconRect,
                scale: scale,
                settings: settings,
                shadowColor: effectiveShadowColor
            )
            text.draw(
                in: textRect,
                withAttributes: textAttributes
            )
        }
    }

    private static func logoWatermarkImage(
        settings: WatermarkSettings,
        renderSize: CGSize
    ) -> UIImage {
        let scale = max(1, min(renderSize.width, renderSize.height) / 390)
        let iconSize = 24 * scale
        let fontSize = 14 * scale
        let gap = 4 * scale
        let padding = 3 * scale
        let text = "HanClip" as NSString
        let font = UIFont.systemFont(ofSize: fontSize, weight: .semibold)
        let shadowOpacity = settings.copyrightShadowOpacity
        let shadowColor = UIColor(hexString: settings.copyrightShadowColorHex)
            ?? HanClipTheme.outputSecondaryUIColor
        let effectiveShadowColor = shadowColor.withAlphaComponent(
            shadowOpacity
        )
        let shadow = Self.watermarkShadow(
            enabled: shadowOpacity > 0,
            color: effectiveShadowColor,
            scale: scale
        )
        let textSize = text.size(
            withAttributes: [
                .font: font,
                .shadow: shadow as Any,
                .strokeColor: shadowColor.withAlphaComponent(
                    0.5 * shadowOpacity
                ),
                .strokeWidth: -0.3
            ]
        )
        let imageSize = CGSize(
            width: ceil(padding * 2 + iconSize + gap + textSize.width),
            height: ceil(padding * 2 + max(iconSize, textSize.height))
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false

        return UIGraphicsImageRenderer(
            size: imageSize,
            format: format
        ).image { _ in
            let iconRect = CGRect(
                x: padding,
                y: padding + (imageSize.height - padding * 2 - iconSize) / 2,
                width: iconSize,
                height: iconSize
            )
            let textRect = CGRect(
                x: iconRect.maxX + gap,
                y: padding
                    + (imageSize.height - padding * 2 - textSize.height) / 2,
                width: textSize.width,
                height: textSize.height
            )

            if let logo = UIImage(named: "LogoMarkV2") {
                let drawLogo = {
                    if let tintColor = Self.copyrightIconTintColor(for: settings) {
                        Self.drawImageAspectFit(
                            logo,
                            in: iconRect,
                            tintColor: tintColor
                        )
                    } else {
                        Self.drawImageAspectFit(logo, in: iconRect)
                    }
                }

                Self.drawWatermarkGlow(
                    color: effectiveShadowColor,
                    scale: scale,
                    draw: drawLogo
                )
            }

            text.draw(
                in: textRect,
                withAttributes: [
                    .font: font,
                    .foregroundColor:
                        UIColor(hexString: settings.copyrightTextColorHex)
                        ?? HanClipTheme.outputPrimaryUIColor,
                    .shadow: shadow as Any,
                    .strokeColor: shadowColor.withAlphaComponent(0.5),
                    .strokeWidth: -0.3
                ]
            )
        }
    }

    private static func watermarkShadow(
        enabled: Bool,
        color: UIColor,
        scale: CGFloat,
        blurRadius: CGFloat? = nil,
        offset: CGSize = .zero
    ) -> NSShadow? {
        guard enabled else { return nil }

        let shadow = NSShadow()
        shadow.shadowColor = color
        shadow.shadowBlurRadius = blurRadius ?? 12 * scale
        shadow.shadowOffset = offset
        return shadow
    }

    private static func drawWatermarkGlow(
        color: UIColor,
        scale: CGFloat,
        draw: () -> Void
    ) {
        guard let context = UIGraphicsGetCurrentContext() else {
            draw()
            return
        }

        context.saveGState()
        context.setShadow(
            offset: .zero,
            blur: 12 * scale,
            color: color.cgColor
        )
        draw()
        context.restoreGState()
    }

    private static func textWatermarkAttributes(
        font: UIFont,
        foregroundColor: UIColor,
        shadow: NSShadow?,
        outlineColor: UIColor,
        outlineWidth: CGFloat = 0.3,
        paragraphStyle: NSParagraphStyle? = nil
    ) -> [NSAttributedString.Key: Any] {
        var attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: foregroundColor
        ]
        if outlineWidth > 0 {
            attributes[.strokeColor] = outlineColor
            attributes[.strokeWidth] = -outlineWidth
        }
        if let shadow {
            attributes[.shadow] = shadow
        }
        if let paragraphStyle {
            attributes[.paragraphStyle] = paragraphStyle
        }
        return attributes
    }

    private static func drawWatermarkPlatformLogo(
        _ platform: WatermarkPlatform,
        in rect: CGRect,
        scale: CGFloat,
        settings: WatermarkSettings,
        shadowColor: UIColor
    ) {
        Self.drawWatermarkGlow(
            color: shadowColor,
            scale: scale
        ) {
        if platform == .custom,
           !settings.customCopyrightIconPath.isEmpty,
           let image = UIImage(contentsOfFile: settings.customCopyrightIconPath) {
            let drawRect = rect.insetBy(dx: 1 * scale, dy: 1 * scale)
            if let tintColor = Self.copyrightIconTintColor(for: settings) {
                Self.drawImageAspectFit(
                    image,
                    in: drawRect,
                    tintColor: tintColor
                )
            } else {
                Self.drawImageAspectFit(image, in: drawRect)
            }
            return
        }

        if let imageName = copyrightPlatformImageName(for: platform),
           let image = UIImage(named: imageName) {
            let drawRect = rect.insetBy(dx: 1 * scale, dy: 1 * scale)
            if let tintColor = Self.copyrightIconTintColor(for: settings) {
                Self.drawImageAspectFit(
                    image,
                    in: drawRect,
                    tintColor: tintColor
                )
            } else {
                Self.drawImageAspectFit(image, in: drawRect)
            }
            return
        }

        switch platform {
        case .hanclip:
            if let logo = UIImage(named: "LogoMarkV2") {
                let markRect = rect.insetBy(dx: 1 * scale, dy: 1 * scale)
                if let tintColor = Self.copyrightIconTintColor(for: settings) {
                    Self.drawImageAspectFit(
                        logo,
                        in: markRect,
                        tintColor: tintColor
                    )
                } else {
                    Self.drawImageAspectFit(logo, in: markRect)
                }
            } else {
                HanClipTheme.outputPrimaryUIColor.setFill()
                UIBezierPath(
                    roundedRect: rect.insetBy(dx: 2 * scale, dy: 2 * scale),
                    cornerRadius: 5 * scale
                ).fill()
            }
        case .instagram:
            let path = UIBezierPath(
                roundedRect: rect.insetBy(dx: 1 * scale, dy: 1 * scale),
                cornerRadius: 7 * scale
            )
            if let context = UIGraphicsGetCurrentContext() {
                context.saveGState()
                path.addClip()
                let colors = [
                    UIColor(red: 0.96, green: 0.77, blue: 0.19, alpha: 1).cgColor,
                    UIColor(red: 0.91, green: 0.20, blue: 0.47, alpha: 1).cgColor,
                    UIColor(red: 0.48, green: 0.20, blue: 0.80, alpha: 1).cgColor
                ] as CFArray
                let gradient = CGGradient(
                    colorsSpace: CGColorSpaceCreateDeviceRGB(),
                    colors: colors,
                    locations: [0, 0.52, 1]
                )
                if let gradient {
                    context.drawLinearGradient(
                        gradient,
                        start: CGPoint(x: rect.minX, y: rect.minY),
                        end: CGPoint(x: rect.maxX, y: rect.maxY),
                        options: []
                    )
                }
                context.restoreGState()
            }
            UIColor.white.setStroke()
            UIColor.white.setFill()
            let lineWidth = max(1, 2 * scale)
            let body = UIBezierPath(
                roundedRect: rect.insetBy(dx: 6 * scale, dy: 6 * scale),
                cornerRadius: 5 * scale
            )
            body.lineWidth = lineWidth
            body.stroke()

            let lens = UIBezierPath(
                ovalIn: CGRect(
                    x: rect.midX - 4 * scale,
                    y: rect.midY - 4 * scale,
                    width: 8 * scale,
                    height: 8 * scale
                )
            )
            lens.lineWidth = lineWidth
            lens.stroke()

            UIBezierPath(
                ovalIn: CGRect(
                    x: rect.maxX - 10 * scale,
                    y: rect.minY + 8 * scale,
                    width: 3 * scale,
                    height: 3 * scale
                )
            ).fill()
        case .facebook:
            UIColor(red: 0.09, green: 0.37, blue: 0.86, alpha: 1).setFill()
            UIBezierPath(ovalIn: rect.insetBy(dx: 1 * scale, dy: 1 * scale))
                .fill()
            UIColor.white.setFill()
            let logo = "f" as NSString
            logo.draw(
                in: rect.offsetBy(dx: 5 * scale, dy: -4 * scale),
                withAttributes: [
                    .font: UIFont.systemFont(
                        ofSize: 32 * scale,
                        weight: .heavy
                    ),
                    .foregroundColor: UIColor.white
                ]
            )
        case .youtube:
            UIColor(red: 1, green: 0, blue: 0, alpha: 1).setFill()
            let body = UIBezierPath(
                roundedRect: rect.insetBy(dx: 1 * scale, dy: 5 * scale),
                cornerRadius: 6 * scale
            )
            body.fill()
            UIColor.white.setFill()

            let play = UIBezierPath()
            play.move(
                to: CGPoint(x: rect.midX - 4 * scale, y: rect.midY - 7 * scale)
            )
            play.addLine(
                to: CGPoint(x: rect.midX - 4 * scale, y: rect.midY + 7 * scale)
            )
            play.addLine(to: CGPoint(x: rect.midX + 8 * scale, y: rect.midY))
            play.close()
            play.fill()
        case .blog:
            UIColor(red: 0.98, green: 0.45, blue: 0.05, alpha: 1).setFill()
            let body = UIBezierPath(
                roundedRect: rect.insetBy(dx: 1 * scale, dy: 1 * scale),
                cornerRadius: 6 * scale
            )
            body.fill()

            let logo = "B" as NSString
            logo.draw(
                in: rect.insetBy(dx: 6 * scale, dy: 2 * scale),
                withAttributes: [
                    .font: UIFont.systemFont(
                        ofSize: 22 * scale,
                        weight: .heavy
                    ),
                    .foregroundColor: UIColor.white
                ]
            )
        case .kakaoTalk, .x, .phone, .homepage, .custom:
            break
        }
        }
    }

    private static func copyrightIconTintColor(
        for settings: WatermarkSettings
    ) -> UIColor? {
        nil
    }

    private static func copyrightPlatformImageName(
        for platform: WatermarkPlatform
    ) -> String? {
        switch platform {
        case .instagram:
            return "CopyrightInstagram"
        case .facebook:
            return "CopyrightFacebook"
        case .youtube:
            return "CopyrightYouTube"
        case .blog:
            return "CopyrightBlog"
        case .kakaoTalk:
            return "CopyrightKakaoTalk"
        case .x:
            return "CopyrightX"
        case .phone:
            return "CopyrightTelephone"
        case .homepage:
            return "CopyrightHomepage"
        case .custom:
            return "CopyrightCustom"
        case .hanclip:
            return nil
        }
    }

    private static func drawImageAspectFit(
        _ image: UIImage,
        in rect: CGRect,
        tintColor: UIColor? = nil
    ) {
        let fitRect = AVMakeRect(aspectRatio: image.size, insideRect: rect)
        if let tintColor {
            guard let context = UIGraphicsGetCurrentContext() else {
                image.draw(in: fitRect)
                return
            }
            context.saveGState()
            image.draw(in: fitRect)
            context.setBlendMode(.sourceIn)
            tintColor.setFill()
            context.fill(fitRect)
            context.restoreGState()
        } else {
            image.draw(in: fitRect)
        }
    }
}

private final class ExportSessionReference: @unchecked Sendable {
    let value: AVAssetExportSession

    init(_ value: AVAssetExportSession) {
        self.value = value
    }
}

private extension UIColor {
    convenience init?(hexString: String) {
        var hex = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        if hex.hasPrefix("#") {
            hex.removeFirst()
        }
        guard hex.count == 6,
              let value = Int(hex, radix: 16)
        else { return nil }

        self.init(
            red: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: 1
        )
    }
}
