import AppKit
import GRImportCore
import SwiftUI

@main
struct GRImportPickerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @State private var model = PickerModel()

    var body: some Scene {
        Window("Import from Ricoh GR", id: "camera-picker") {
            PickerView(model: model)
                .frame(minWidth: 620, minHeight: 460)
                .task { await model.load() }
        }
        .defaultSize(width: 900, height: 660)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@MainActor
@Observable
final class PickerModel {
    var captures: [CameraCapture] = []
    var previews: [String: NSImage] = [:]
    var failedPreviews: Set<String> = []
    var selected: Set<String> = []
    var format: LiveSelection.Format = .both {
        didSet { selected.formIntersection(visible.map(\.id)) }
    }
    var loading = false
    var staging = false
    var error: String?
    var progress = 0
    var total = 0
    var fileBytes: Int64 = 0
    var fileTotal: Int64?
    var staged: URL?
    private var session: PickerSession?
    private var previewTask: Task<Void, Never>?
    private var transferTask: Task<Void, Never>?
    private var transferID: UUID?

    var visible: [CameraCapture] {
        captures.filter { !$0.originals(format: format).isEmpty }
    }

    var selectedFileCount: Int {
        visible.filter { selected.contains($0.id) }.reduce(0) { $0 + $1.originals(format: format).count }
    }

    func load() async {
        guard !loading, !staging else { return }
        loading = true
        error = nil
        previewTask?.cancel()
        await previewTask?.value
        defer { loading = false }
        do {
            let connected = try await PickerSession.connect()
            session = connected
            captures = connected.captures
            previews = [:]
            failedPreviews = []
            selected = []
            startPreviews()
        } catch {
            self.error = "Connect your Mac to the camera’s Wi-Fi, then try again. \(error.localizedDescription)"
        }
    }

    private func startPreviews() {
        guard let session else { return }
        let pending = captures.filter { previews[$0.id] == nil }
        previewTask = Task { [weak self] in
            for capture in pending {
                guard !Task.isCancelled else { return }
                do {
                    let data = try await session.thumbnail(captureID: capture.id)
                    guard !Task.isCancelled else { return }
                    if let image = NSImage(data: data) {
                        self?.previews[capture.id] = image
                        self?.failedPreviews.remove(capture.id)
                    } else {
                        self?.failedPreviews.insert(capture.id)
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.failedPreviews.insert(capture.id)
                }
            }
        }
    }

    func toggle(_ capture: CameraCapture) {
        if selected.contains(capture.id) { selected.remove(capture.id) }
        else { selected.insert(capture.id) }
    }

    func prepare() {
        guard let session, !staging, !selected.isEmpty else { return }
        staging = true
        error = nil
        progress = 0
        fileBytes = 0
        fileTotal = nil
        total = selectedFileCount
        let ids = selected
        let format = format
        let id = UUID()
        transferID = id
        previewTask?.cancel()
        transferTask = Task {
            await previewTask?.value
            defer { staging = false }
            do {
                let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("GRImport/Imports")
                let batch = try await session.stage(captureIDs: ids, format: format, into: root, onProgress: { done, count in
                    await MainActor.run {
                        self.progress = done
                        self.total = count
                        self.fileBytes = 0
                        self.fileTotal = nil
                    }
                }, onFileProgress: { index, bytes, expected in
                    Task { @MainActor in
                        guard self.staging, self.transferID == id, self.progress == index else { return }
                        self.fileBytes = max(self.fileBytes, bytes)
                        self.fileTotal = expected
                    }
                })
                staged = batch
                if let index = CommandLine.arguments.firstIndex(of: "--result-file"),
                   CommandLine.arguments.indices.contains(index + 1) {
                    let result = URL(fileURLWithPath: CommandLine.arguments[index + 1])
                    try Data(batch.path.utf8).write(to: result, options: .withoutOverwriting)
                    NSApp.terminate(nil)
                }
            } catch where Task.isCancelled {
                startPreviews()
            } catch {
                if let networkError = error as? URLError, [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost].contains(networkError.code) {
                    self.error = "Camera connection interrupted. Reconnect its Wi-Fi and try again."
                } else {
                    self.error = error.localizedDescription
                }
                startPreviews()
            }
        }
    }

    func cancel() {
        if staging { transferTask?.cancel() }
        else { NSApp.terminate(nil) }
    }
}

struct PickerView: View {
    @Bindable var model: PickerModel
    private let columns = [GridItem(.adaptive(minimum: 144), spacing: 12)]

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let staged = model.staged {
                ContentUnavailableView {
                    Label("Ready for Lightroom", systemImage: "checkmark.circle")
                } description: {
                    Text("Open the staged folder in Lightroom’s Import dialog and use Copy.")
                } actions: {
                    Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([staged]) }
                }
            } else if model.loading && model.captures.isEmpty {
                ProgressView("Reading camera storage…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.captures.isEmpty {
                ContentUnavailableView {
                    Label("No photos available", systemImage: "camera")
                } description: {
                    Text(model.error ?? "Connect your Mac to the camera’s Wi-Fi.")
                } actions: {
                    Button("Try Again") { Task { await model.load() } }
                }
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(model.visible) { capture in
                            tile(capture)
                        }
                    }
                    .padding(16)
                }
                .disabled(model.staging)
            }
            Divider()
            footer
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Label("Ricoh GR", systemImage: "camera")
                .font(.headline)
            if !model.captures.isEmpty {
                Text("\(model.visible.count) captures").foregroundStyle(.secondary)
            }
            Spacer()
            Picker("Format", selection: $model.format) {
                Text("RAW + JPEG").tag(LiveSelection.Format.both)
                Text("RAW only").tag(LiveSelection.Format.raw)
                Text("JPEG only").tag(LiveSelection.Format.jpeg)
            }
            .pickerStyle(.menu)
            .fixedSize()
            Button {
                Task { await model.load() }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
                    .labelStyle(.iconOnly)
            }
            .help("Refresh camera storage")
        }
        .padding(16)
        .disabled(model.staging || model.loading || model.staged != nil)
    }

    private func tile(_ capture: CameraCapture) -> some View {
        let selected = model.selected.contains(capture.id)
        return Button {
            model.toggle(capture)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                ZStack(alignment: .topTrailing) {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color(nsColor: .controlBackgroundColor))
                        .overlay {
                            if let image = model.previews[capture.id] {
                                Image(nsImage: image).resizable().scaledToFit()
                            } else if model.failedPreviews.contains(capture.id) {
                                Image(systemName: "photo").foregroundStyle(.secondary)
                            } else {
                                ProgressView().controlSize(.small)
                            }
                        }
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title2)
                        .foregroundStyle(selected ? Color.accentColor : .white)
                        .padding(7)
                        .background(.black.opacity(0.45), in: Circle())
                        .padding(5)
                }
                .aspectRatio(3 / 2, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(selected ? Color.accentColor : Color.clear, lineWidth: 3)
                }
                Text(capture.name).font(.callout).lineLimit(1)
                Text(capture.storage == .card ? "microSD" : "Internal storage")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(capture.name), \(capture.storage == .card ? "microSD" : "Internal storage")")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func formattedBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error = model.error, !model.captures.isEmpty {
                Text(error).foregroundStyle(.secondary)
            }
            if model.staging {
                ProgressView(value: Double(model.progress), total: Double(max(1, model.total))) {
                    Text("Downloading \(min(model.progress + 1, model.total)) of \(model.total) originals")
                }
                if let expected = model.fileTotal, expected > 0 {
                    ProgressView(value: Double(min(model.fileBytes, expected)), total: Double(expected)) {
                        Text("\(formattedBytes(model.fileBytes)) of \(formattedBytes(expected))")
                    }
                } else {
                    Text("Connecting to the camera…").foregroundStyle(.secondary)
                }
            }
            HStack {
                Button("Select All") { model.selected = Set(model.visible.map(\.id)) }
                    .disabled(model.staging || model.visible.isEmpty || model.staged != nil)
                Button("Deselect All") { model.selected = [] }
                    .disabled(model.staging || model.selected.isEmpty || model.staged != nil)
                Text("\(model.selected.count) selected · \(model.selectedFileCount) files")
                    .foregroundStyle(.secondary)
                Spacer()
                Button(model.staged == nil ? "Cancel" : "Done") { model.cancel() }
                    .keyboardShortcut(.cancelAction)
                Button("Continue to Lightroom") { model.prepare() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.selected.isEmpty || model.staging || model.loading || model.staged != nil)
            }
        }
        .padding(16)
    }
}
