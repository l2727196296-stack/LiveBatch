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
                Text("相册里的 MP4、文件 App 里的视频都能转。转换在本机完成。")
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
            append("正在导出相册里的视频…")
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
            if let movie = try? await item.loadTransferable(type: VideoFile.self) {
                out.append(movie.url)
                continue
            }
            if let url = await loadFileURL(from: item) {
                out.append(url)
                continue
            }
            notes.append("  · 第 \(idx + 1) 个导出失败（可能是 iCloud 未下载完，先打开该视频加载）")
        }
        return (out, notes)
    }

    private func loadFileURL(from item: PhotosPickerItem) async -> URL? {
        let types = [
            UTType.mpeg4Movie.identifier,
            UTType.quickTimeMovie.identifier,
            UTType.movie.identifier,
            "public.mpeg-4",
            "com.apple.quicktime-movie",
            "public.movie",
        ]
        for typeId in types {
            if let url = await withCheckedContinuation({ (cont: CheckedContinuation<URL?, Never>) in
                item.loadFileRepresentation(forTypeIdentifier: typeId) { url, error in
                    // 回调里的 url 出作用域会失效，必须当场拷贝
                    guard let url, error == nil else {
                        cont.resume(returning: nil)
                        return
                    }
                    let dest = FileManager.default.temporaryDirectory
                        .appendingPathComponent("pick-\(UUID().uuidString)-\(url.lastPathComponent)")
                    do {
                        try? FileManager.default.removeItem(at: dest)
                        try FileManager.default.copyItem(at: url, to: dest)
                        cont.resume(returning: dest)
                    } catch {
                        cont.resume(returning: nil)
                    }
                }
            }) {
                return url
            }
        }
        return nil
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

#Preview {
    ContentView()
}
