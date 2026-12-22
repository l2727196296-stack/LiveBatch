import AVFoundation
import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @State private var items: [PhotosPickerItem] = []
    @State private var fileURLs: [URL] = []
    @State private var log: [String] = ["选视频或从「文件」导入 MOV，一键批量存成 LIVE。"]
    @State private var busy = false
    @State private var progress: Double = 0
    @State private var showImporter = false

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text("免费自用 · 批量视频 → 相册 LIVE")
                    .font(.title2.bold())
                Text("相册视频（含 iCloud）与「文件」里的 MOV 都可批量转换。")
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
                        Label("从文件选 MOV", systemImage: "folder")
                    }
                    .buttonStyle(.bordered)
                    .disabled(busy)
                }

                if !fileURLs.isEmpty || !items.isEmpty {
                    Text("已选 \(max(fileURLs.count, items.count)) 个")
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
                allowedContentTypes: [.movie, .mpeg4Movie, .quickTimeMovie],
                allowsMultipleSelection: true
            ) { result in
                switch result {
                case .success(let urls):
                    for u in urls {
                        _ = u.startAccessingSecurityScopedResource()
                    }
                    fileURLs = urls
                    items = []
                    append("已从文件选入 \(urls.count) 个")
                case .failure(let e):
                    append("选文件失败：\(e.localizedDescription)")
                }
            }
            .onChange(of: items) { _, newItems in
                fileURLs = []
                append("已从相册选入 \(newItems.count) 个（点下方开始处理）")
            }
        }
    }

    private func append(_ s: String) {
        log.append(s)
    }

    @MainActor
    private func runBatch() async {
        busy = true
        progress = 0
        defer { busy = false }

        var urls = fileURLs
        if urls.isEmpty {
            append("正在从相册导出视频（iCloud 会先下载）…")
            let granted = await LivePhotoMaker.requestLibraryReadAccess()
            if !granted {
                append("✗ 需要「照片」读取权限才能从相册导出。请到 设置→LiveBatch 打开照片权限。")
                return
            }
            urls = await exportPickerItems(items)
        }
        guard !urls.isEmpty else {
            append("没有可处理的视频（相册导出失败或未选中）")
            return
        }

        var ok = 0
        for (i, url) in urls.enumerated() {
            append("[\(i + 1)/\(urls.count)] \(url.lastPathComponent)")
            let result = await withCheckedContinuation { cont in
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

    private func exportPickerItems(_ items: [PhotosPickerItem]) async -> [URL] {
        var out: [URL] = []
        for (idx, item) in items.enumerated() {
            do {
                if let url = try await AlbumVideoExporter.url(from: item) {
                    out.append(url)
                    await MainActor.run {
                        append("  · 已导出相册第 \(idx + 1) 个 → \(url.lastPathComponent)")
                    }
                } else {
                    await MainActor.run {
                        append("  · 相册第 \(idx + 1) 个无法导出")
                    }
                }
            } catch {
                await MainActor.run {
                    append("  · 相册第 \(idx + 1) 个失败：\(error.localizedDescription)")
                }
            }
        }
        return out
    }
}

/// 从 PhotosPicker / PHAsset 可靠导出本地可读写视频文件（支持 iCloud）。
enum AlbumVideoExporter {
    enum ExportError: LocalizedError {
        case noIdentifier
        case assetMissing
        case exportFailed(String)

        var errorDescription: String? {
            switch self {
            case .noIdentifier: return "选中项没有相册 ID"
            case .assetMissing: return "找不到对应相册资源"
            case .exportFailed(let s): return s
            }
        }
    }

    static func url(from item: PhotosPickerItem) async throws -> URL? {
        // 1) Preferred: PHAsset export (works for library / iCloud videos)
        if let id = item.itemIdentifier {
            return try await exportPHAsset(localIdentifier: id)
        }
        // 2) Fallback: Transferable file copy (multiple UTTypes)
        if let file = try await item.loadTransferable(type: PickedVideoFile.self) {
            return file.url
        }
        return nil
    }

    private static func exportPHAsset(localIdentifier: String) async throws -> URL {
        let result = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let asset = result.firstObject else { throw ExportError.assetMissing }

        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.version = .current

        return try await withCheckedThrowingContinuation { cont in
            PHImageManager.default().requestExportSession(
                forVideo: asset,
                options: options,
                exportPreset: AVAssetExportPresetPassthrough
            ) { session, info in
                if let err = info?[PHImageErrorKey] as? Error {
                    cont.resume(throwing: err)
                    return
                }
                // Passthrough may be nil for some assets — fall back to highest quality
                if let session {
                    export(session: session, preferredExt: "mov", continuation: cont)
                    return
                }
                PHImageManager.default().requestExportSession(
                    forVideo: asset,
                    options: options,
                    exportPreset: AVAssetExportPresetHighestQuality
                ) { session2, info2 in
                    if let err = info2?[PHImageErrorKey] as? Error {
                        cont.resume(throwing: err)
                        return
                    }
                    guard let session2 else {
                        cont.resume(throwing: ExportError.exportFailed("系统未能创建导出会话"))
                        return
                    }
                    export(session: session2, preferredExt: "mp4", continuation: cont)
                }
            }
        }
    }

    private static func export(
        session: AVAssetExportSession,
        preferredExt: String,
        continuation: CheckedContinuation<URL, Error>
    ) {
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("album-\(UUID().uuidString).\(preferredExt)")
        try? FileManager.default.removeItem(at: dest)
        session.outputURL = dest
        if preferredExt == "mov" {
            session.outputFileType = .mov
        } else {
            session.outputFileType = .mp4
        }
        session.exportAsynchronously {
            switch session.status {
            case .completed:
                continuation.resume(returning: dest)
            case .failed, .cancelled:
                let msg = session.error?.localizedDescription ?? "导出状态 \(session.status.rawValue)"
                continuation.resume(throwing: ExportError.exportFailed(msg))
            default:
                continuation.resume(throwing: ExportError.exportFailed("导出未完成"))
            }
        }
    }
}

struct PickedVideoFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .mpeg4Movie, shouldAttemptToOpenInPlace: false) { file in
            SentTransferredFile(file.url)
        } importing: { received in
            try Self.copyReceived(received)
        }
        FileRepresentation(contentType: .quickTimeMovie, shouldAttemptToOpenInPlace: false) { file in
            SentTransferredFile(file.url)
        } importing: { received in
            try Self.copyReceived(received)
        }
        FileRepresentation(contentType: .movie, shouldAttemptToOpenInPlace: false) { file in
            SentTransferredFile(file.url)
        } importing: { received in
            try Self.copyReceived(received)
        }
    }

    private static func copyReceived(_ received: ReceivedTransferredFile) throws -> PickedVideoFile {
        let name = received.file.lastPathComponent
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("pick-\(UUID().uuidString)-\(name)")
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.copyItem(at: received.file, to: dest)
        return PickedVideoFile(url: dest)
    }
}

#Preview {
    ContentView()
}
