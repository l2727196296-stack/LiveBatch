import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @State private var items: [PhotosPickerItem] = []
    @State private var fileURLs: [URL] = []
    @State private var log: [String] = ["选视频或从「文件」导入扫码下好的 MOV，一键批量存成 LIVE。"]
    @State private var busy = false
    @State private var progress: Double = 0
    @State private var showImporter = false

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text("免费自用 · 批量视频 → 相册 LIVE")
                    .font(.title2.bold())
                Text("配合电脑「Live 图转换」扫码下载的 MOV 使用。不经过 iCloud 上传，不订阅任何 App。")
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
            .onChange(of: items) { newItems in
                fileURLs = []
                append("已从相册选入 \(newItems.count) 个")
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
            append("正在导出相册里的视频…")
            urls = await exportPickerItems(items)
        }
        guard !urls.isEmpty else {
            append("没有可处理的视频")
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
        for item in items {
            if let movie = try? await item.loadTransferable(type: VideoFile.self) {
                out.append(movie.url)
            }
        }
        return out
    }
}

struct VideoFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { file in
            SentTransferredFile(file.url)
        } importing: { received in
            let name = received.file.lastPathComponent
            let dest = FileManager.default.temporaryDirectory.appendingPathComponent("pick-\(UUID().uuidString)-\(name)")
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.copyItem(at: received.file, to: dest)
            return Self(url: dest)
        }
    }
}

#Preview {
    ContentView()
}
