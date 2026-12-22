import AVFoundation
import CoreLocation
import ImageIO
import Photos
import UIKit
import UniformTypeIdentifiers

/// 把视频（MP4 / MOV 均可）写成系统相册里的 Live Photo，并尽量写入机型 / 时间 / 定位等元数据。
enum LivePhotoMaker {
    struct Resources {
        let imageURL: URL
        let videoURL: URL
        let captureDate: Date
        let location: CLLocation
    }

    /// 机型 + 定位必填（定位坐标由用户自选，不写死某一城）。
    /// 镜头/ISO 等为合理占位（源视频通常没有真相机 EXIF）。
    struct MetaProfile {
        var deviceModel: String = "iPhone 17 Pro"
        var software: String = "18.2"
        var lensModel: String = "iPhone 17 Pro back camera 24mm f/1.78"
        var focalLengthMM: Double = 24
        var fNumber: Double = 1.78
        var iso: Int = 200
        var exposureTime: Double = 1.0 / 50.0
        /// 必填：调用方必须设好
        var latitude: Double = 34.3416
        var longitude: Double = 108.9398
        var captureDate: Date = Date()
        /// 静帧优先 HEIC（相册里显示 HEIF）；失败则回退高质量 JPEG
        var preferHEIC: Bool = true
    }

    enum MakerError: LocalizedError {
        case noPhotoAccess
        case noVideoTrack
        case imageFailed
        case missingLocation
        case writeFailed(String)

        var errorDescription: String? {
            switch self {
            case .noPhotoAccess: return "请允许访问照片图库"
            case .noVideoTrack: return "视频里没有画面轨道"
            case .imageFailed: return "无法生成静帧"
            case .missingLocation: return "必须选择定位（机型+定位都要有）"
            case .writeFailed(let s): return s
            }
        }
    }

    private static var activeMeta = MetaProfile()

    static func saveVideoAsLivePhoto(
        videoURL: URL,
        meta: MetaProfile = MetaProfile(),
        progress: @escaping (Double) -> Void,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        activeMeta = meta
        requestPhotoAccess { granted in
            guard granted else {
                completion(.failure(MakerError.noPhotoAccess))
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let resources = try pair(from: videoURL, progress: progress)
                    save(resources: resources) { result in
                        DispatchQueue.main.async { completion(result) }
                    }
                } catch {
                    DispatchQueue.main.async { completion(.failure(error)) }
                }
            }
        }
    }

    static func requestLibraryReadAccess() async -> Bool {
        await withCheckedContinuation { cont in
            let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            switch status {
            case .authorized, .limited:
                cont.resume(returning: true)
            case .notDetermined:
                PHPhotoLibrary.requestAuthorization(for: .readWrite) { s in
                    cont.resume(returning: s == .authorized || s == .limited)
                }
            default:
                cont.resume(returning: false)
            }
        }
    }

    private static func requestPhotoAccess(completion: @escaping (Bool) -> Void) {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        switch status {
        case .authorized, .limited:
            completion(true)
        case .notDetermined:
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { s in
                completion(s == .authorized || s == .limited)
            }
        default:
            let add = PHPhotoLibrary.authorizationStatus(for: .addOnly)
            switch add {
            case .authorized, .limited:
                completion(true)
            case .notDetermined:
                PHPhotoLibrary.requestAuthorization(for: .addOnly) { s in
                    completion(s == .authorized || s == .limited)
                }
            default:
                completion(false)
            }
        }
    }

    private static func pair(from videoURL: URL, progress: @escaping (Double) -> Void) throws -> Resources {
        let meta = activeMeta
        let id = UUID().uuidString
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("LiveBatch", isDirectory: true)
        try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)

        let rawStill = try makeKeyStill(from: videoURL, to: cache.appendingPathComponent("\(id)-raw.jpg"))
        let stillURL: URL
        if meta.preferHEIC {
            let heic = cache.appendingPathComponent("\(id).heic")
            if let u = try? stampMetadata(id, ontoImage: rawStill, saveTo: heic, asHEIC: true) {
                stillURL = u
            } else {
                stillURL = try stampMetadata(id, ontoImage: rawStill, saveTo: cache.appendingPathComponent("\(id).jpg"), asHEIC: false)
            }
        } else {
            stillURL = try stampMetadata(id, ontoImage: rawStill, saveTo: cache.appendingPathComponent("\(id).jpg"), asHEIC: false)
        }

        let pairedMOV = try stampAssetID(id, ontoVideo: videoURL, saveTo: cache.appendingPathComponent("\(id).mov"), progress: progress)
        let loc = CLLocation(latitude: meta.latitude, longitude: meta.longitude)
        return Resources(imageURL: stillURL, videoURL: pairedMOV, captureDate: meta.captureDate, location: loc)
    }

    private static func makeKeyStill(from videoURL: URL, to dest: URL) throws -> URL {
        let asset = AVURLAsset(url: videoURL)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        // 0 = 不缩放，尽量按源分辨率抽帧
        gen.maximumSize = .zero
        let duration = asset.duration
        let t = CMTimeMultiplyByFloat64(duration, multiplier: 0.5)
        let cg = try gen.copyCGImage(at: t, actualTime: nil)
        let ui = UIImage(cgImage: cg)
        // 临时静帧用最高 JPEG 质量；最终仍优先写成 HEIC
        guard let data = ui.jpegData(compressionQuality: 1.0) else { throw MakerError.imageFailed }
        try data.write(to: dest, options: .atomic)
        return dest
    }

    private static func stampMetadata(
        _ assetID: String,
        ontoImage imageURL: URL,
        saveTo dest: URL,
        asHEIC: Bool
    ) throws -> URL {
        let meta = activeMeta
        guard let src = CGImageSourceCreateWithURL(imageURL as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil)
        else { throw MakerError.imageFailed }

        let uti = (asHEIC ? UTType.heic.identifier : UTType.jpeg.identifier) as CFString
        guard let destWriter = CGImageDestinationCreateWithURL(dest as CFURL, uti, 1, nil)
        else { throw MakerError.imageFailed }

        var props = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]
        props[kCGImagePropertyMakerAppleDictionary] = ["17": assetID]

        var tiff = (props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]) ?? [:]
        tiff[kCGImagePropertyTIFFMake] = "Apple"
        tiff[kCGImagePropertyTIFFModel] = meta.deviceModel
        tiff[kCGImagePropertyTIFFSoftware] = meta.software
        props[kCGImagePropertyTIFFDictionary] = tiff

        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy:MM:dd HH:mm:ss"
        let dateStr = df.string(from: meta.captureDate)

        var exif = (props[kCGImagePropertyExifDictionary] as? [CFString: Any]) ?? [:]
        exif[kCGImagePropertyExifDateTimeOriginal] = dateStr
        exif[kCGImagePropertyExifDateTimeDigitized] = dateStr
        exif[kCGImagePropertyExifLensModel] = meta.lensModel
        exif[kCGImagePropertyExifFocalLength] = meta.focalLengthMM
        exif[kCGImagePropertyExifFNumber] = meta.fNumber
        exif[kCGImagePropertyExifISOSpeedRatings] = [meta.iso]
        exif[kCGImagePropertyExifExposureTime] = meta.exposureTime
        exif[kCGImagePropertyExifBodySerialNumber] = "LiveBatch"
        props[kCGImagePropertyExifDictionary] = exif

        var gps = (props[kCGImagePropertyGPSDictionary] as? [CFString: Any]) ?? [:]
        gps[kCGImagePropertyGPSLatitude] = abs(meta.latitude)
        gps[kCGImagePropertyGPSLatitudeRef] = meta.latitude >= 0 ? "N" : "S"
        gps[kCGImagePropertyGPSLongitude] = abs(meta.longitude)
        gps[kCGImagePropertyGPSLongitudeRef] = meta.longitude >= 0 ? "E" : "W"
        props[kCGImagePropertyGPSDictionary] = gps

        props[kCGImageDestinationLossyCompressionQuality] = 1.0
        CGImageDestinationAddImage(destWriter, cg, props as CFDictionary)
        guard CGImageDestinationFinalize(destWriter) else { throw MakerError.imageFailed }
        return dest
    }

    /// 优先「无损 remux」（不重编码音视频码流），只重封装为 MOV 并写入 Live 配对元数据。
    /// 个别编码不兼容 passthrough 时才回退重编码。
    private static func stampAssetID(
        _ assetID: String,
        ontoVideo videoURL: URL,
        saveTo dest: URL,
        progress: @escaping (Double) -> Void
    ) throws -> URL {
        if let url = try? remuxVideo(
            assetID,
            from: videoURL,
            to: dest,
            passthrough: true,
            progress: progress
        ) {
            return url
        }
        progress(0.05)
        return try remuxVideo(
            assetID,
            from: videoURL,
            to: dest,
            passthrough: false,
            progress: progress
        )
    }

    private static func remuxVideo(
        _ assetID: String,
        from videoURL: URL,
        to dest: URL,
        passthrough: Bool,
        progress: @escaping (Double) -> Void
    ) throws -> URL {
        let meta = activeMeta
        let asset = AVURLAsset(url: videoURL)
        guard let videoTrack = asset.tracks(withMediaType: .video).first else { throw MakerError.noVideoTrack }

        try? FileManager.default.removeItem(at: dest)
        let writer = try AVAssetWriter(outputURL: dest, fileType: .mov)

        let reader = try AVAssetReader(asset: asset)
        let videoOut: AVAssetReaderTrackOutput
        let videoIn: AVAssetWriterInput

        if passthrough {
            // nil = 压缩样本直通，不解码/不重编码
            videoOut = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: nil)
            videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: nil)
        } else {
            videoOut = AVAssetReaderTrackOutput(
                track: videoTrack,
                outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            )
            let size = videoTrack.naturalSize.applying(videoTrack.preferredTransform)
            let width = max(16, Int(abs(size.width).rounded()))
            let height = max(16, Int(abs(size.height).rounded()))
            // 回退：尽量用 HEVC 高码率，少伤画质
            var settings: [String: Any] = [
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
            ]
            if writer.canApply(outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
            ], forMediaType: .video) {
                settings[AVVideoCodecKey] = AVVideoCodecType.hevc
                settings[AVVideoCompressionPropertiesKey] = [
                    AVVideoAverageBitRateKey: max(8_000_000, width * height * 12),
                ]
            } else {
                settings[AVVideoCodecKey] = AVVideoCodecType.h264
                settings[AVVideoCompressionPropertiesKey] = [
                    AVVideoAverageBitRateKey: max(8_000_000, width * height * 10),
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                ]
            }
            videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        }
        videoIn.transform = videoTrack.preferredTransform
        videoIn.expectsMediaDataInRealTime = false
        guard reader.canAdd(videoOut) else { throw MakerError.writeFailed("无法读取视频轨") }
        reader.add(videoOut)
        guard writer.canAdd(videoIn) else { throw MakerError.writeFailed("无法写入视频轨") }
        writer.add(videoIn)

        var audioIn: AVAssetWriterInput?
        var audioOut: AVAssetReaderTrackOutput?
        var audioReader: AVAssetReader?
        if let audioTrack = asset.tracks(withMediaType: .audio).first {
            let ar = try AVAssetReader(asset: asset)
            let ao = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
            guard ar.canAdd(ao) else { throw MakerError.writeFailed("无法读取音轨") }
            ar.add(ao)
            let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: nil)
            ai.expectsMediaDataInRealTime = false
            if writer.canAdd(ai) {
                writer.add(ai)
                audioReader = ar
                audioOut = ao
                audioIn = ai
            }
        }

        writer.metadata = movieMetadata(assetID: assetID, meta: meta)

        let stillAdaptor = stillImageAdaptor()
        writer.add(stillAdaptor.assetWriterInput)

        guard writer.startWriting() else {
            throw MakerError.writeFailed(writer.error?.localizedDescription ?? "无法开始写入")
        }
        writer.startSession(atSourceTime: .zero)
        guard reader.startReading() else {
            throw MakerError.writeFailed(reader.error?.localizedDescription ?? "无法开始读取")
        }
        audioReader?.startReading()

        let frameCount = max(1, Int(CMTimeGetSeconds(asset.duration) * Double(max(videoTrack.nominalFrameRate, 30))))
        let stillRange = stillTimeRange(duration: asset.duration, frameCount: frameCount)
        stillAdaptor.append(AVTimedMetadataGroup(items: [stillImageItem()], timeRange: stillRange))

        let videoQ = DispatchQueue(label: "livebatch.video")
        let audioQ = DispatchQueue(label: "livebatch.audio")
        let group = DispatchGroup()
        var frame = 0
        var copyFailed = false

        group.enter()
        videoIn.requestMediaDataWhenReady(on: videoQ) {
            while videoIn.isReadyForMoreMediaData {
                if let buf = videoOut.copyNextSampleBuffer() {
                    frame += 1
                    progress(min(0.95, Double(frame) / Double(frameCount)))
                    if !videoIn.append(buf) {
                        copyFailed = true
                        videoIn.markAsFinished()
                        group.leave()
                        break
                    }
                } else {
                    videoIn.markAsFinished()
                    group.leave()
                    break
                }
            }
        }

        if let audioIn, let audioOut {
            group.enter()
            audioIn.requestMediaDataWhenReady(on: audioQ) {
                while audioIn.isReadyForMoreMediaData {
                    if let buf = audioOut.copyNextSampleBuffer() {
                        if !audioIn.append(buf) {
                            copyFailed = true
                            audioIn.markAsFinished()
                            group.leave()
                            break
                        }
                    } else {
                        audioIn.markAsFinished()
                        group.leave()
                        break
                    }
                }
            }
        }

        group.wait()
        let sem = DispatchSemaphore(value: 0)
        var writeError: Error?
        writer.finishWriting {
            if writer.status != .completed {
                writeError = MakerError.writeFailed(writer.error?.localizedDescription ?? "写入失败")
            }
            sem.signal()
        }
        sem.wait()
        if let writeError { throw writeError }
        if copyFailed { throw MakerError.writeFailed(passthrough ? "无损直通失败" : "写入样本失败") }
        progress(1)
        return dest
    }

    private static func movieMetadata(assetID: String, meta: MetaProfile) -> [AVMetadataItem] {
        var metaItems: [AVMetadataItem] = []

        let idItem = AVMutableMetadataItem()
        idItem.key = "com.apple.quicktime.content.identifier" as NSString
        idItem.keySpace = AVMetadataKeySpace(rawValue: "mdta")
        idItem.value = assetID as NSString
        idItem.dataType = "com.apple.metadata.datatype.UTF-8"
        metaItems.append(idItem)

        let makeItem = AVMutableMetadataItem()
        makeItem.keySpace = .common
        makeItem.key = AVMetadataKey.commonKeyMake as NSString
        makeItem.value = "Apple" as NSString
        metaItems.append(makeItem)

        let modelItem = AVMutableMetadataItem()
        modelItem.keySpace = .common
        modelItem.key = AVMetadataKey.commonKeyModel as NSString
        modelItem.value = meta.deviceModel as NSString
        metaItems.append(modelItem)

        let createdItem = AVMutableMetadataItem()
        createdItem.keySpace = .common
        createdItem.key = AVMetadataKey.commonKeyCreationDate as NSString
        createdItem.value = meta.captureDate as NSDate
        metaItems.append(createdItem)

        let locItem = AVMutableMetadataItem()
        locItem.keySpace = .common
        locItem.key = AVMetadataKey.commonKeyLocation as NSString
        let locStr = String(format: "%+08.4f%+09.4f/", meta.latitude, meta.longitude)
        locItem.value = locStr as NSString
        metaItems.append(locItem)

        return metaItems
    }

    private static func stillImageAdaptor() -> AVAssetWriterInputMetadataAdaptor {
        let spec: [AnyHashable: Any] = [
            kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String:
                "mdta/com.apple.quicktime.still-image-time",
            kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String:
                "com.apple.metadata.datatype.int8",
        ]
        var desc: CMFormatDescription?
        CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: kCFAllocatorDefault,
            metadataType: kCMMetadataFormatType_Boxed,
            metadataSpecifications: [spec] as CFArray,
            formatDescriptionOut: &desc
        )
        let input = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: desc)
        return AVAssetWriterInputMetadataAdaptor(assetWriterInput: input)
    }

    private static func stillImageItem() -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.key = "com.apple.quicktime.still-image-time" as NSString
        item.keySpace = AVMetadataKeySpace(rawValue: "mdta")
        item.value = 0 as NSNumber
        item.dataType = "com.apple.metadata.datatype.int8"
        return item
    }

    private static func stillTimeRange(duration: CMTime, frameCount: Int) -> CMTimeRange {
        let frames = max(frameCount, 1)
        let frameDur = CMTime(value: duration.value / Int64(frames), timescale: duration.timescale)
        var t = duration
        t.value = Int64(Double(duration.value) * 0.5)
        return CMTimeRange(start: t, duration: frameDur)
    }

    private static func save(resources: Resources, completion: @escaping (Result<Void, Error>) -> Void) {
        PHPhotoLibrary.shared().performChanges({
            let req = PHAssetCreationRequest.forAsset()
            req.creationDate = resources.captureDate
            req.location = resources.location
            let opt = PHAssetResourceCreationOptions()
            req.addResource(with: .photo, fileURL: resources.imageURL, options: opt)
            req.addResource(with: .pairedVideo, fileURL: resources.videoURL, options: opt)
        }, completionHandler: { ok, err in
            if let err {
                completion(.failure(err))
            } else if ok {
                completion(.success(()))
            } else {
                completion(.failure(MakerError.writeFailed("保存失败")))
            }
        })
    }
}
