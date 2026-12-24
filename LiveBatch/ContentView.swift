import AVFoundation
import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @State private var items: [PhotosPickerItem] = []
    @State private var fileURLs: [URL] = []
    @State private var scopedURLs: [URL] = []
    @State private var log: [String] = ["从相册或文件选视频（MP4 / MOV 均可），批量存成 LIVE。手机本地完成，不依赖电脑。"]
    @State private var busy = false
    @State private var progress: Double = 0
    @State private var showImporter = false

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text("批量视频 → 相册 LIVE")
                    .font(.title2.bold())
                Text("相册 / 文件均可。系统 Live 必须是「静帧 + 配对 MOV」，所以会重封装，不是原文件拷贝。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                HStack {
                    PhotosPicker(selection: $items, maxSelectionCount: 30, matching: .videos) {
                        Label("从相册选视频", systemImage: "photo.on.rectangle")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy)

                    Button {
                        showImporter = true
                    } label: {
                        Label("从文件选", systemImage: "folder")
                    }
                    .buttonStyle(.bordered)
                    .disabled(busy)
                }

                if !fileURLs.isEmpty {
                    Text("已选 \(fileURLs.count) 个文件")
                        .font(.footnote)
                }

                Button {
                    Task { await runBatch() }
                } label: {
                    if busy {
                        ProgressView(value: progress)
                            .frame(maxWidth: .infinity)
                    } else {
                        Text("开始批量保存到相册")
                            .frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(busy || (items.isEmpty && fileURLs.isEmpty))

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(log.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.caption.monospaced())
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(10)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 12))
            }
            .padding()
            .navigationTitle("LiveBatch")
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [.mpeg4Movie, .quickTimeMovie, .movie],
                allowsMultipleSelection: true
            ) { result in
                switch result {
                case .success(let urls):
                    releaseScopedAccess()
                    var kept: [URL] = []
                    for u in urls {
                        if u.startAccessingSecurityScopedResource() {
                            scopedURLs.append(u)
                        }
                        kept.append(u)
                    }
                    fileURLs = kept
                    items = []
                    append("已从文件选入 \(kept.count) 个")
                case .failure(let e):
                    append("选文件失败：\(e.localizedDescription)")
                }
            }
            .onChange(of: items) { _ in
                releaseScopedAccess()
                fileURLs = []
                if !items.isEmpty {
                    append("已从相册选入 \(items.count) 个")
                }
            }
        }
    }

    private func releaseScopedAccess() {
        for u in scopedURLs {
            u.stopAccessingSecurityScopedResource()
        }
        scopedURLs = []
    }

    private func append(_ s: String) {
        log.append(s)
    }

    @MainActor
    private func runBatch() async {
        busy = true
        progress = 0
        defer {
            busy = false
            releaseScopedAccess()
        }

        let access = await LivePhotoMaker.ensurePhotoAccess()
        guard access else {
            append("✗ 请到 设置 → LiveBatch → 照片，允许访问（需要读取相册视频）")
            return
        }

        var urls = fileURLs
        if urls.isEmpty {
            append("正在从相册导出原片（PhotoKit，可下 iCloud）…")
            let exported = await exportPickerItems(items)
            urls = exported.urls
            for note in exported.notes {
                append(note)
            }
        }
        guard !urls.isEmpty else {
            append("没有可处理的视频。若相册导出失败：先在「照片」里打开该视频等加载完，或用「从文件选」。")
            return
        }

        var ok = 0
        for (i, url) in urls.enumerated() {
            append("[\(i + 1)/\(urls.count)] \(url.lastPathComponent)")
            let result = await withCheckedContinuation { (cont: CheckedContinuation<Result<Void, Error>, Never>) in
                LivePhotoMaker.saveVideoAsLivePhoto(
                    videoURL: url,
                    progress: { p in
                        Task { @MainActor in
                            progress = (Double(i) + p) / Double(urls.count)
                        }
                    },
                    completion: { cont.resume(returning: $0) }
                )
            }
            switch result {
            case .success:
                ok += 1
                append("  ✓ 已写入相册 LIVE")
            case .failure(let e):
                append("  ✗ \(e.localizedDescription)")
            }
        }
        append("完成：成功 \(ok)/\(urls.count)。去系统「照片」查看。")
        progress = 1
    }

    private func exportPickerItems(_ items: [PhotosPickerItem]) async -> (urls: [URL], notes: [String]) {
        var out: [URL] = []
        var notes: [String] = []
        for (idx, item) in items.enumerated() {
            // 根因：相册资产用 Transferable/FileRepresentation 经常拿不到可读文件；
            // Files 的 MOV 有真实 URL 所以一直能过。必须走 PhotoKit 导出。
            if let url = await exportViaPhotoKit(item) {
                out.append(url)
                continue
            }
            if let movie = try? await item.loadTransferable(type: VideoFile.self) {
                out.append(movie.url)
                notes.append("  · 第 \(idx + 1) 个：PhotoKit 未命中，已用 Transferable 文件兜底")
                continue
            }
            if let raw = try? await item.loadTransferable(type: VideoDataFile.self) {
                out.append(raw.url)
                notes.append("  · 第 \(idx + 1) 个：PhotoKit 未命中，已用 Data 兜底")
                continue
            }
            notes.append("  · 第 \(idx + 1) 个导出失败（无 localId / iCloud 未下完 / 权限不足）")
        }
        return (out, notes)
    }

    /// 用 PHAsset + 资源写出 / AVAsset，拿到可被 AVAssetReader 打开的本地文件。
    private func exportViaPhotoKit(_ item: PhotosPickerItem) async -> URL? {
        guard let localId = item.itemIdentifier else { return nil }
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [localId], options: nil)
        guard let asset = fetched.firstObject, asset.mediaType == .video else { return nil }

        if let url = await writeOriginalVideoResource(asset) {
            return url
        }
        return await requestAVAssetFile(asset)
    }

    private func writeOriginalVideoResource(_ asset: PHAsset) async -> URL? {
        let resources = PHAssetResource.assetResources(for: asset)
        let preferred =
            resources.first(where: { $0.type == .fullSizeVideo })
            ?? resources.first(where: { $0.type == .video })
            ?? resources.first(where: { $0.type == .pairedVideo })
        guard let resource = preferred else { return nil }

        let ext: String = {
            let name = resource.originalFilename as NSString
            let e = name.pathExtension.lowercased()
            if !e.isEmpty { return e }
            return "mov"
        }()
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("ph-\(UUID().uuidString).\(ext)")
        try? FileManager.default.removeItem(at: dest)

        do {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let opts = PHAssetResourceRequestOptions()
                opts.isNetworkAccessAllowed = true
                PHAssetResourceManager.default().writeData(for: resource, toFile: dest, options: opts) { error in
                    if let error {
                        cont.resume(throwing: error)
                    } else {
                        cont.resume()
                    }
                }
            }
            return dest
        } catch {
            try? FileManager.default.removeItem(at: dest)
            return nil
        }
    }

    private func requestAVAssetFile(_ asset: PHAsset) async -> URL? {
        await withCheckedContinuation { cont in
            let opts = PHVideoRequestOptions()
            opts.isNetworkAccessAllowed = true
            opts.deliveryMode = .highQualityFormat
            opts.version = .current
            PHImageManager.default().requestAVAsset(forVideo: asset, options: opts) { avAsset, _, info in
                if let cancelled = info?[PHImageCancelledKey] as? Bool, cancelled {
                    cont.resume(returning: nil)
                    return
                }
                if let urlAsset = avAsset as? AVURLAsset {
                    let src = urlAsset.url
                    let ext = src.pathExtension.isEmpty ? "mov" : src.pathExtension
                    let dest = FileManager.default.temporaryDirectory
                        .appendingPathComponent("ph-av-\(UUID().uuidString).\(ext)")
                    do {
                        try? FileManager.default.removeItem(at: dest)
                        try FileManager.default.copyItem(at: src, to: dest)
                        cont.resume(returning: dest)
                    } catch {
                        cont.resume(returning: src)
                    }
                    return
                }
                // AVComposition（部分剪辑/慢动作）：导出成临时 MOV
                guard let exportable = avAsset else {
                    cont.resume(returning: nil)
                    return
                }
                let dest = FileManager.default.temporaryDirectory
                    .appendingPathComponent("ph-export-\(UUID().uuidString).mov")
                try? FileManager.default.removeItem(at: dest)
                guard let session = AVAssetExportSession(asset: exportable, presetName: AVAssetExportPresetHighestQuality) else {
                    cont.resume(returning: nil)
                    return
                }
                session.outputURL = dest
                session.outputFileType = .mov
                session.exportAsynchronously {
                    if session.status == .completed {
                        cont.resume(returning: dest)
                    } else {
                        cont.resume(returning: nil)
                    }
                }
            }
        }
    }
}

struct VideoFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .mpeg4Movie) { file in
            SentTransferredFile(file.url)
        } importing: { received in
            try Self.copyReceived(received.file)
        }
        FileRepresentation(contentType: .quickTimeMovie) { file in
            SentTransferredFile(file.url)
        } importing: { received in
            try Self.copyReceived(received.file)
        }
        FileRepresentation(contentType: .movie) { file in
            SentTransferredFile(file.url)
        } importing: { received in
            try Self.copyReceived(received.file)
        }
    }

    private static func copyReceived(_ file: URL) throws -> VideoFile {
        let name = file.lastPathComponent
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("pick-\(UUID().uuidString)-\(name)")
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.copyItem(at: file, to: dest)
        return Self(url: dest)
    }
}

/// Transferable 兜底：部分环境只给 Data
struct VideoDataFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(importedContentType: .mpeg4Movie) { data in
            try Self.write(data, ext: "mp4")
        }
        DataRepresentation(importedContentType: .quickTimeMovie) { data in
            try Self.write(data, ext: "mov")
        }
        DataRepresentation(importedContentType: .movie) { data in
            try Self.write(data, ext: "mp4")
        }
    }

    private static func write(_ data: Data, ext: String) throws -> VideoDataFile {
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("pick-\(UUID().uuidString).\(ext)")
        try data.write(to: dest, options: .atomic)
        return Self(url: dest)
    }
}

#Preview {
    ContentView()
}
