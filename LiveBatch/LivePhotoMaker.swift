import AVFoundation
import ImageIO
import Photos
import UIKit
import UniformTypeIdentifiers

/// 把视频写成系统相册 Live Photo（本机完成，支持相册 MP4 / MOV 等）。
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
        Task {
            let granted = await ensurePhotoAccess()
            guard granted else {
                DispatchQueue.main.async {
                    completion(.failure(MakerError.noPhotoAccess))
                }
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try prepareAssetReadable(videoURL)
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

    /// 读写权限：相册选视频要读，写入 LIVE 要写。
    static func ensurePhotoAccess() async -> Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        switch status {
        case .authorized, .limited:
            return true
        case .notDetermined:
            let s = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            return s == .authorized || s == .limited
        default:
            return false
        }
    }

    enum MakerError: LocalizedError {
        case noPhotoAccess
        case noVideoTrack
        case imageFailed
        case unreadable
        case writeFailed(String)

        var errorDescription: String? {
            switch self {
            case .noPhotoAccess: return "请允许访问照片图库（设置 → LiveBatch → 照片）"
            case .noVideoTrack: return "视频里没有画面轨道（或格式系统读不了）"
            case .imageFailed: return "无法生成静帧"
            case .unreadable: return "视频还没就绪（iCloud 未下完或文件损坏）"
            case .writeFailed(let s): return s
            }
        }
    }

    /// 等 AVAsset 把 duration / tracks 加载完，避免相册 MP4 刚拷出来时读到空轨。
    private static func prepareAssetReadable(_ url: URL) throws {
        let asset = AVURLAsset(url: url)
        let keys = ["playable", "tracks", "duration"]
        let sem = DispatchSemaphore(value: 0)
        var loadError: Error?
        asset.loadValuesAsynchronously(forKeys: keys) {
            for k in keys {
                var err: NSError?
                if asset.statusOfValue(forKey: k, error: &err) == .failed {
                    loadError = err
                }
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 60)
        if let loadError { throw loadError }
        if CMTimeCompare(asset.duration, .zero) <= 0 {
            throw MakerError.unreadable
        }
        if asset.tracks(withMediaType: .video).isEmpty {
            throw MakerError.noVideoTrack
        }
    }

    private static func pair(from videoURL: URL, progress: @escaping (Double) -> Void) throws -> Resources {
        let id = UUID().uuidString
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("LiveBatch", isDirectory: true)
        try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let keyJPG = try makeKeyJPEG(from: videoURL, to: cache.appendingPathComponent("\(id)-raw.jpg"))
        let pairedJPG = try stampAssetID(id, ontoImage: keyJPG, saveTo: cache.appendingPathComponent("\(id).jpg"))
        let pairedMOV = try stampAssetID(
            id,
            ontoVideo: videoURL,
            saveTo: cache.appendingPathComponent("\(id).mov"),
            progress: progress
        )
        return Resources(imageURL: pairedJPG, videoURL: pairedMOV)
    }

    private static func makeKeyJPEG(from videoURL: URL, to dest: URL) throws -> URL {
        let asset = AVURLAsset(url: videoURL)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 1920, height: 1920)
        let duration = asset.duration
        let mid = CMTimeMultiplyByFloat64(duration, multiplier: 0.5)
        let cg = try gen.copyCGImage(at: mid, actualTime: nil)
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
        var tiff = (props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]) ?? [:]
        tiff[kCGImagePropertyTIFFMake] = "Apple"
        tiff[kCGImagePropertyTIFFModel] = "iPhone 15 Pro"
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
        guard let videoTrack = asset.tracks(withMediaType: .video).first else {
            throw MakerError.noVideoTrack
        }

        try? FileManager.default.removeItem(at: dest)
        let writer = try AVAssetWriter(outputURL: dest, fileType: .mov)

        let reader = try AVAssetReader(asset: asset)
        let videoOut = AVAssetReaderTrackOutput(
            track: videoTrack,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        videoOut.alwaysCopiesSampleData = false
        reader.add(videoOut)

        // 不要把 preferredTransform 再乘进宽高，否则竖屏相机会「转两次」花屏/侧躺。
        // 用轨道原始尺寸（偶数对齐）+ 保留 transform，交给系统按矩阵显示。
        var width = abs(videoTrack.naturalSize.width)
        var height = abs(videoTrack.naturalSize.height)
        if width < 2 || height < 2 {
            throw MakerError.writeFailed("视频分辨率无效")
        }
        width = max(2, (width / 2).rounded(.down) * 2)
        height = max(2, (height / 2).rounded(.down) * 2)

        let videoIn = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: Int(width * height * 4),
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                ],
            ]
        )
        videoIn.transform = videoTrack.preferredTransform
        videoIn.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoIn) else {
            throw MakerError.writeFailed("无法添加视频轨")
        }
        writer.add(videoIn)

        // 音轨：尽量带上；失败则静音 LIVE（总比整段失败强）
        var audioIn: AVAssetWriterInput?
        var audioOut: AVAssetReaderTrackOutput?
        var audioReader: AVAssetReader?
        if let audioTrack = asset.tracks(withMediaType: .audio).first {
            do {
                // 固定立体声 AAC，兼容大多数相册视频；读失败则整段跳过音轨
                let channels = 2
                let sampleRate = 44100.0
                let ar = try AVAssetReader(asset: asset)
                let ao = AVAssetReaderTrackOutput(
                    track: audioTrack,
                    outputSettings: [
                        AVFormatIDKey: kAudioFormatLinearPCM,
                        AVLinearPCMIsBigEndianKey: false,
                        AVLinearPCMIsFloatKey: false,
                        AVLinearPCMBitDepthKey: 16,
                    ]
                )
                ao.alwaysCopiesSampleData = false
                if ar.canAdd(ao) {
                    ar.add(ao)
                    let ai = AVAssetWriterInput(
                        mediaType: .audio,
                        outputSettings: [
                            AVFormatIDKey: kAudioFormatMPEG4AAC,
                            AVNumberOfChannelsKey: channels,
                            AVSampleRateKey: sampleRate,
                            AVEncoderBitRateKey: 128_000,
                        ]
                    )
                    ai.expectsMediaDataInRealTime = false
                    if writer.canAdd(ai) {
                        writer.add(ai)
                        audioReader = ar
                        audioOut = ao
                        audioIn = ai
                    }
                }
            } catch {
                // 忽略音轨，继续只写画面
                audioIn = nil
                audioOut = nil
                audioReader = nil
            }
        }

        let idItem = AVMutableMetadataItem()
        idItem.key = "com.apple.quicktime.content.identifier" as NSString
        idItem.keySpace = AVMetadataKeySpace(rawValue: "mdta")
        idItem.value = assetID as NSString
        idItem.dataType = "com.apple.metadata.datatype.UTF-8"
        writer.metadata = [idItem]

        let stillAdaptor = stillImageAdaptor()
        guard writer.canAdd(stillAdaptor.assetWriterInput) else {
            throw MakerError.writeFailed("无法添加 Live 元数据轨")
        }
        writer.add(stillAdaptor.assetWriterInput)

        guard writer.startWriting() else {
            throw MakerError.writeFailed(writer.error?.localizedDescription ?? "无法开始写入")
        }
        writer.startSession(atSourceTime: .zero)
        guard reader.startReading() else {
            throw MakerError.writeFailed(reader.error?.localizedDescription ?? "无法读取视频")
        }
        _ = audioReader?.startReading()

        let duration = asset.duration
        let fps = Double(videoTrack.nominalFrameRate)
        let frameCount = max(1, Int(CMTimeGetSeconds(duration) * max(fps, 1)))
        let stillRange = stillTimeRange(duration: duration, frameCount: frameCount)
        stillAdaptor.append(AVTimedMetadataGroup(items: [stillImageItem()], timeRange: stillRange))

        let videoQ = DispatchQueue(label: "livebatch.video")
        let audioQ = DispatchQueue(label: "livebatch.audio")
        let group = DispatchGroup()
        var frame = 0

        group.enter()
        videoIn.requestMediaDataWhenReady(on: videoQ) {
            while videoIn.isReadyForMoreMediaData {
                if reader.status == .failed {
                    videoIn.markAsFinished()
                    group.leave()
                    break
                }
                if let buf = videoOut.copyNextSampleBuffer() {
                    frame += 1
                    progress(min(0.95, Double(frame) / Double(frameCount)))
                    if !videoIn.append(buf) {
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

        if let audioIn, let audioOut, let audioReader {
            group.enter()
            audioIn.requestMediaDataWhenReady(on: audioQ) {
                while audioIn.isReadyForMoreMediaData {
                    if audioReader.status == .failed {
                        audioIn.markAsFinished()
                        group.leave()
                        break
                    }
                    if let buf = audioOut.copyNextSampleBuffer() {
                        if !audioIn.append(buf) {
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

        let waitResult = group.wait(timeout: .now() + 600)
        if waitResult == .timedOut {
            throw MakerError.writeFailed("转码超时")
        }

        let sem = DispatchSemaphore(value: 0)
        var writeError: Error?
        writer.finishWriting {
            if writer.status != .completed {
                writeError = MakerError.writeFailed(writer.error?.localizedDescription ?? "写入失败")
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 120)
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
        let frameDur: CMTime
        if duration.value > 0, duration.timescale > 0 {
            frameDur = CMTime(value: max(1, duration.value / Int64(frames)), timescale: duration.timescale)
        } else {
            frameDur = CMTime(seconds: 0.04, preferredTimescale: 600)
        }
        var t = duration
        if duration.value > 0 {
            t.value = Int64(Double(duration.value) * 0.5)
        }
        return CMTimeRange(start: t, duration: frameDur)
    }

    private static func save(resources: Resources, completion: @escaping (Result<Void, Error>) -> Void) {
        PHPhotoLibrary.shared().performChanges({
            let req = PHAssetCreationRequest.forAsset()
            let opt = PHAssetResourceCreationOptions()
            opt.shouldMoveFile = false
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
