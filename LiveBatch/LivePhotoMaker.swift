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
        let location: CLLocation?
    }

    /// 生成「看起来像本机实况」的元数据。镜头/ISO 等为合理占位（原视频没有真实相机 EXIF 时无法还原）。
    struct MetaProfile {
        var deviceModel: String = "iPhone 17 Pro"
        var software: String = "18.2"
        var lensModel: String = "iPhone 17 Pro back camera 24mm f/1.78"
        var focalLengthMM: Double = 24
        var fNumber: Double = 1.78
        var iso: Int = 200
        var exposureTime: Double = 1.0 / 50.0
        /// 默认咸阳附近（可按需要改）
        var latitude: Double? = 34.3296
        var longitude: Double? = 108.7090
        var captureDate: Date = Date()
        /// 静帧优先 HEIC（相册里显示 HEIF）；失败则回退 JPEG
        var preferHEIC: Bool = true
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

    enum MakerError: LocalizedError {
        case noPhotoAccess
        case noVideoTrack
        case imageFailed
        case writeFailed(String)

        var errorDescription: String? {
            switch self {
            case .noPhotoAccess: return "请允许访问照片图库"
            case .noVideoTrack: return "视频里没有画面轨道"
            case .imageFailed: return "无法生成静帧"
            case .writeFailed(let s): return s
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
        let loc: CLLocation?
        if let lat = meta.latitude, let lon = meta.longitude {
            loc = CLLocation(latitude: lat, longitude: lon)
        } else {
            loc = nil
        }
        return Resources(imageURL: stillURL, videoURL: pairedMOV, captureDate: meta.captureDate, location: loc)
    }

    private static func makeKeyStill(from videoURL: URL, to dest: URL) throws -> URL {
        let asset = AVURLAsset(url: videoURL)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        // 尽量保留源分辨率（上限 4K 级，避免内存爆）
        gen.maximumSize = CGSize(width: 4032, height: 4032)
        let duration = asset.duration
        let t = CMTimeMultiplyByFloat64(duration, multiplier: 0.5)
        let cg = try gen.copyCGImage(at: t, actualTime: nil)
        let ui = UIImage(cgImage: cg)
        guard let data = ui.jpegData(compressionQuality: 0.95) else { throw MakerError.imageFailed }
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

        if let lat = meta.latitude, let lon = meta.longitude {
            var gps = (props[kCGImagePropertyGPSDictionary] as? [CFString: Any]) ?? [:]
            gps[kCGImagePropertyGPSLatitude] = abs(lat)
            gps[kCGImagePropertyGPSLatitudeRef] = lat >= 0 ? "N" : "S"
            gps[kCGImagePropertyGPSLongitude] = abs(lon)
            gps[kCGImagePropertyGPSLongitudeRef] = lon >= 0 ? "E" : "W"
            props[kCGImagePropertyGPSDictionary] = gps
        }

        CGImageDestinationAddImage(destWriter, cg, props as CFDictionary)
        guard CGImageDestinationFinalize(destWriter) else { throw MakerError.imageFailed }
        return dest
    }

    private static func stampAssetID(
        _ assetID: String,
        ontoVideo videoURL: URL,
        saveTo dest: URL,
        progress: @escaping (Double) -> Void
    ) throws -> URL {
        let meta = activeMeta
        let asset = AVURLAsset(url: videoURL)
        guard let videoTrack = asset.tracks(withMediaType: .video).first else { throw MakerError.noVideoTrack }

        try? FileManager.default.removeItem(at: dest)
        let writer = try AVAssetWriter(outputURL: dest, fileType: .mov)

        let reader = try AVAssetReader(asset: asset)
        let videoOut = AVAssetReaderTrackOutput(
            track: videoTrack,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        reader.add(videoOut)

        let size = videoTrack.naturalSize.applying(videoTrack.preferredTransform)
        let width = max(16, abs(size.width))
        let height = max(16, abs(size.height))
        let videoIn = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
            ]
        )
        videoIn.transform = videoTrack.preferredTransform
        videoIn.expectsMediaDataInRealTime = false
        writer.add(videoIn)

        var audioIn: AVAssetWriterInput?
        var audioOut: AVAssetReaderTrackOutput?
        var audioReader: AVAssetReader?
        if let audioTrack = asset.tracks(withMediaType: .audio).first {
            let ar = try AVAssetReader(asset: asset)
            let ao = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
            ar.add(ao)
            let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: nil)
            ai.expectsMediaDataInRealTime = false
            writer.add(ai)
            audioReader = ar
            audioOut = ao
            audioIn = ai
        }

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

        if let lat = meta.latitude, let lon = meta.longitude {
            let locItem = AVMutableMetadataItem()
            locItem.keySpace = .common
            locItem.key = AVMetadataKey.commonKeyLocation as NSString
            // ISO 6709
            let locStr = String(format: "%+08.4f%+09.4f/", lat, lon)
            locItem.value = locStr as NSString
            metaItems.append(locItem)
        }

        writer.metadata = metaItems

        let stillAdaptor = stillImageAdaptor()
        writer.add(stillAdaptor.assetWriterInput)

        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        reader.startReading()
        audioReader?.startReading()

        let frameCount = max(1, Int(CMTimeGetSeconds(asset.duration) * Double(videoTrack.nominalFrameRate)))
        let stillRange = stillTimeRange(duration: asset.duration, frameCount: frameCount)
        stillAdaptor.append(AVTimedMetadataGroup(items: [stillImageItem()], timeRange: stillRange))

        let videoQ = DispatchQueue(label: "livebatch.video")
        let audioQ = DispatchQueue(label: "livebatch.audio")
        let group = DispatchGroup()
        var frame = 0

        group.enter()
        videoIn.requestMediaDataWhenReady(on: videoQ) {
            while videoIn.isReadyForMoreMediaData {
                if let buf = videoOut.copyNextSampleBuffer() {
                    frame += 1
                    progress(min(0.95, Double(frame) / Double(frameCount)))
                    if !videoIn.append(buf) { break }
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
                        _ = audioIn.append(buf)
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
        progress(1)
        return dest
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
            if let loc = resources.location {
                req.location = loc
            }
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
