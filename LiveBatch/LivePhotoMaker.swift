import AVFoundation
import ImageIO
import Photos
import UIKit
import UniformTypeIdentifiers

/// 把视频（可选静帧）写成系统相册里的 Live Photo。基于 LimitPoint/LivePhoto 思路，API 已按新系统改过。
enum LivePhotoMaker {
    struct Resources {
        let imageURL: URL
        let videoURL: URL
    }

    static func saveVideoAsLivePhoto(
        videoURL: URL,
        progress: @escaping (Double) -> Void,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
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

    /// 读取相册视频（含 PHAsset 导出）需要读权限；写入 LIVE 仍走下面的 add 权限。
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
        // Prefer readWrite so album-export + save work with one grant.
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        switch status {
        case .authorized, .limited:
            completion(true)
        case .notDetermined:
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { s in
                completion(s == .authorized || s == .limited)
            }
        default:
            // Fall back to add-only for save path if read was denied earlier.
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
        let id = UUID().uuidString
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("LiveBatch", isDirectory: true)
        try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let keyJPG = try makeKeyJPEG(from: videoURL, to: cache.appendingPathComponent("\(id)-raw.jpg"))
        let pairedJPG = try stampAssetID(id, ontoImage: keyJPG, saveTo: cache.appendingPathComponent("\(id).jpg"))
        let pairedMOV = try stampAssetID(id, ontoVideo: videoURL, saveTo: cache.appendingPathComponent("\(id).mov"), progress: progress)
        return Resources(imageURL: pairedJPG, videoURL: pairedMOV)
    }

    private static func makeKeyJPEG(from videoURL: URL, to dest: URL) throws -> URL {
        let asset = AVURLAsset(url: videoURL)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 1920, height: 1920)
        let t = CMTimeMultiplyByFloat64(asset.duration, multiplier: 0.5)
        let cg = try gen.copyCGImage(at: t, actualTime: nil)
        let ui = UIImage(cgImage: cg)
        guard let data = ui.jpegData(compressionQuality: 0.95) else { throw MakerError.imageFailed }
        try data.write(to: dest, options: .atomic)
        return dest
    }

    private static func stampAssetID(_ assetID: String, ontoImage imageURL: URL, saveTo dest: URL) throws -> URL {
        guard let src = CGImageSourceCreateWithURL(imageURL as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil),
              let destWriter = CGImageDestinationCreateWithURL(dest as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw MakerError.imageFailed }

        var props = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]
        props[kCGImagePropertyMakerAppleDictionary] = ["17": assetID]
        // 可选：看起来像 iPhone（系统仍可能改写拍摄设备，但尽量带上）
        var tiff = (props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]) ?? [:]
        tiff[kCGImagePropertyTIFFMake] = "Apple"
        tiff[kCGImagePropertyTIFFModel] = "iPhone 18 Pro Max"
        props[kCGImagePropertyTIFFDictionary] = tiff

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
        let width = abs(size.width)
        let height = abs(size.height)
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

        let idItem = AVMutableMetadataItem()
        idItem.key = "com.apple.quicktime.content.identifier" as NSString
        idItem.keySpace = AVMetadataKeySpace(rawValue: "mdta")
        idItem.value = assetID as NSString
        idItem.dataType = "com.apple.metadata.datatype.UTF-8"
        writer.metadata = [idItem]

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
