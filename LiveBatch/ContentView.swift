import AVFoundation
import CoreLocation
import MapKit
import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @State private var items: [PhotosPickerItem] = []
    @State private var fileURLs: [URL] = []
    @State private var log: [String] = [
        "两条线都能用：",
        "① 相册里的视频（MP4/实况源片等）直接转 LIVE",
        "② 电脑预处理后的 MOV，从「文件」导入再转 LIVE",
    ]
    @State private var busy = false
    @State private var progress: Double = 0
    @State private var showImporter = false
    @State private var showMapPicker = false

    /// 机型 + 定位都必有；定位可自选（默认西安，可改）
    @State private var selectedDevice = DeviceProfile.presets[0]
    @State private var selectedCoord = CLLocationCoordinate2D(latitude: 34.3416, longitude: 108.9398)
    @State private var selectedPlaceName: String = "西安"

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text("免费自用 · 批量视频 → 相册 LIVE")
                    .font(.title2.bold())
                Text("相册 MP4 与文件 MOV 两条线都能用；视频尽量无损直通，机型+定位必写。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                metaRow

                HStack {
                    PhotosPicker(selection: $items, maxSelectionCount: 30, matching: .videos) {
                        Label("相册视频", systemImage: "photo.on.rectangle")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy)

                    Button {
                        showImporter = true
                    } label: {
                        Label("文件 MOV/MP4", systemImage: "folder")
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
                    append("已从文件选入 \(urls.count) 个（电脑预处理 MOV / 本机 MP4 都行）")
                case .failure(let e):
                    append("选文件失败：\(e.localizedDescription)")
                }
            }
            .onChange(of: items) { _, newItems in
                fileURLs = []
                append("已从相册选入 \(newItems.count) 个（点下方开始处理）")
            }
            .sheet(isPresented: $showMapPicker) {
                LocationPickerSheet(
                    coordinate: $selectedCoord,
                    placeName: $selectedPlaceName
                )
            }
        }
    }

    private var metaRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("机型 + 定位（必写，可自选）")
                .font(.subheadline.weight(.semibold))

            Picker("机型", selection: $selectedDevice) {
                ForEach(DeviceProfile.presets) { d in
                    Text(d.model).tag(d)
                }
            }
            .pickerStyle(.menu)
            .disabled(busy)

            HStack {
                Image(systemName: "mappin.and.ellipse")
                Text(selectedPlaceName)
                    .lineLimit(2)
                Spacer()
                Button("选位置") { showMapPicker = true }
                    .buttonStyle(.bordered)
                    .disabled(busy)
            }
            .font(.footnote)
        }
        .padding(10)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private func append(_ s: String) {
        log.append(s)
    }

    private func currentMeta() -> LivePhotoMaker.MetaProfile {
        var meta = LivePhotoMaker.MetaProfile()
        meta.deviceModel = selectedDevice.model
        meta.lensModel = selectedDevice.lensModel
        meta.focalLengthMM = selectedDevice.focalLengthMM
        meta.fNumber = selectedDevice.fNumber
        meta.captureDate = Date()
        meta.latitude = selectedCoord.latitude
        meta.longitude = selectedCoord.longitude
        return meta
    }

    @MainActor
    private func runBatch() async {
        busy = true
        progress = 0
        defer { busy = false }

        let meta = currentMeta()
        append("机型：\(meta.deviceModel)")
        append("定位：\(selectedPlaceName)（\(String(format: "%.4f", meta.latitude)), \(String(format: "%.4f", meta.longitude))）")
        append("画质：优先无损直通（不重编码）")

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
                    meta: meta,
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

// MARK: - 机型预设

struct DeviceProfile: Identifiable, Hashable {
    let id: String
    let model: String
    let lensModel: String
    let focalLengthMM: Double
    let fNumber: Double

    static let presets: [DeviceProfile] = [
        .init(id: "17p", model: "iPhone 17 Pro", lensModel: "iPhone 17 Pro back camera 24mm f/1.78", focalLengthMM: 24, fNumber: 1.78),
        .init(id: "17pm", model: "iPhone 17 Pro Max", lensModel: "iPhone 17 Pro Max back camera 24mm f/1.78", focalLengthMM: 24, fNumber: 1.78),
        .init(id: "16p", model: "iPhone 16 Pro", lensModel: "iPhone 16 Pro back camera 24mm f/1.78", focalLengthMM: 24, fNumber: 1.78),
        .init(id: "16pm", model: "iPhone 16 Pro Max", lensModel: "iPhone 16 Pro Max back camera 24mm f/1.78", focalLengthMM: 24, fNumber: 1.78),
        .init(id: "15pm", model: "iPhone 15 Pro Max", lensModel: "iPhone 15 Pro Max back camera 24mm f/1.78", focalLengthMM: 24, fNumber: 1.78),
        .init(id: "14pm", model: "iPhone 14 Pro Max", lensModel: "iPhone 14 Pro Max back camera 24mm f/1.78", focalLengthMM: 24, fNumber: 1.78),
    ]
}

// MARK: - 地图自选定位（必选）

struct LocationPickerSheet: View {
    @Binding var coordinate: CLLocationCoordinate2D
    @Binding var placeName: String
    @Environment(\.dismiss) private var dismiss

    @State private var draft: CLLocationCoordinate2D
    @State private var camera: MapCameraPosition
    @StateObject private var locator = CurrentLocationHelper()
    @State private var resolving = false

    private let presets: [(String, Double, Double)] = [
        ("北京", 39.9042, 116.4074),
        ("上海", 31.2304, 121.4737),
        ("广州", 23.1291, 113.2644),
        ("深圳", 22.5431, 114.0579),
        ("杭州", 30.2741, 120.1551),
        ("成都", 30.5728, 104.0668),
        ("西安", 34.3416, 108.9398),
        ("咸阳", 34.3296, 108.7090),
    ]

    init(coordinate: Binding<CLLocationCoordinate2D>, placeName: Binding<String>) {
        _coordinate = coordinate
        _placeName = placeName
        let c = coordinate.wrappedValue
        _draft = State(initialValue: c)
        _camera = State(initialValue: .region(
            MKCoordinateRegion(
                center: c,
                span: MKCoordinateSpan(latitudeDelta: 0.05, longitudeDelta: 0.05)
            )
        ))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        Button("当前位置") {
                            useCurrentLocation()
                        }
                        .buttonStyle(.bordered)

                        ForEach(presets, id: \.0) { p in
                            Button(p.0) {
                                let c = CLLocationCoordinate2D(latitude: p.1, longitude: p.2)
                                draft = c
                                camera = .region(
                                    MKCoordinateRegion(
                                        center: c,
                                        span: MKCoordinateSpan(latitudeDelta: 0.05, longitudeDelta: 0.05)
                                    )
                                )
                                Task { await confirm(c, fallbackName: p.0) }
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 10)
                }

                Text("点地图选任意位置，或用上方城市快捷项（定位必写）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)

                MapReader { proxy in
                    Map(position: $camera) {
                        Marker("选中位置", coordinate: draft)
                    }
                    .mapStyle(.standard)
                    .onTapGesture { screenPoint in
                        if let c = proxy.convert(screenPoint, from: .local) {
                            draft = c
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                Button {
                    Task { await confirm(draft, fallbackName: "自定义位置") }
                } label: {
                    if resolving {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                    } else {
                        Text("确认使用此位置")
                            .frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.borderedProminent)
                .padding()
                .disabled(resolving)
            }
            .navigationTitle("选择定位")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .onChange(of: locator.coordinate?.latitude) { _, _ in
                guard let loc = locator.coordinate else { return }
                draft = loc
                camera = .region(
                    MKCoordinateRegion(
                        center: loc,
                        span: MKCoordinateSpan(latitudeDelta: 0.03, longitudeDelta: 0.03)
                    )
                )
            }
        }
    }

    private func useCurrentLocation() {
        locator.request()
        if let loc = locator.coordinate {
            draft = loc
            camera = .region(
                MKCoordinateRegion(
                    center: loc,
                    span: MKCoordinateSpan(latitudeDelta: 0.03, longitudeDelta: 0.03)
                )
            )
            Task { await confirm(loc, fallbackName: "当前位置") }
        }
    }

    @MainActor
    private func confirm(_ c: CLLocationCoordinate2D, fallbackName: String) async {
        resolving = true
        defer { resolving = false }
        coordinate = c
        placeName = await reverseName(c) ?? fallbackName
        dismiss()
    }

    private func reverseName(_ c: CLLocationCoordinate2D) async -> String? {
        let geocoder = CLGeocoder()
        let loc = CLLocation(latitude: c.latitude, longitude: c.longitude)
        guard let marks = try? await geocoder.reverseGeocodeLocation(loc),
              let m = marks.first
        else { return nil }
        let parts = [m.administrativeArea, m.locality, m.subLocality, m.name]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
        // 去重相邻重复
        var uniq: [String] = []
        for p in parts where uniq.last != p {
            uniq.append(p)
        }
        return uniq.isEmpty ? nil : uniq.joined(separator: " ")
    }
}

// MARK: - 定位助手

final class CurrentLocationHelper: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var coordinate: CLLocationCoordinate2D?
    private let manager = CLLocationManager()

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    func request() {
        manager.requestWhenInUseAuthorization()
        manager.requestLocation()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        coordinate = locations.last?.coordinate
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // ignore; user can tap map instead
    }
}

// MARK: - 相册导出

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
        if let id = item.itemIdentifier {
            return try await exportPHAsset(localIdentifier: id)
        }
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
