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
                .task {
                    delegate.cleanup = { await model.close() }
                    delegate.needsCleanup = { model.needsCleanup }
                    if CommandLine.arguments.contains("--scan-only") {
                        await model.discoverCameras()
                        let message = "Bluetooth scan finished; \(model.cameras.count) Ricoh camera(s). \(model.bluetoothDiagnosticState)\n"
                        try? FileHandle.standardOutput.write(contentsOf: Data(message.utf8))
                        if let error = model.connectionError {
                            try? FileHandle.standardError.write(contentsOf: Data((error + "\n").utf8))
                        }
                        NSApp.terminate(nil)
                    }
                }
        }
        .defaultSize(width: 900, height: 660)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var cleanup: (() async -> Void)?
    var needsCleanup: (() -> Bool)?
    private var terminating = false

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminating, needsCleanup?() == true, let cleanup else { return .terminateNow }
        terminating = true
        Task {
            await cleanup()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@MainActor
@Observable
final class PickerModel {
    var captures: [CameraCapture] = []
    var previews: [String: CGImage] = [:]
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
    var retrying = false
    var staged: URL?
    var cameras: [BluetoothCamera] = []
    var scanning = false
    var connecting = false
    var connectionError: String?
    var connection: RicohConnection?
    private var bluetooth: MacBluetoothTransport?
    private var connectionTask: Task<Void, Never>?
    private var session: PickerSession?
    private var previewTask: Task<Void, Never>?
    private var transferTask: Task<Void, Never>?
    private var transferID: UUID?

    var bluetoothDiagnosticState: String { bluetooth?.diagnosticState ?? "Bluetooth not initialized" }

    var needsCleanup: Bool { session != nil || connection != nil || staging || connecting }
    var hasCameraSession: Bool { session != nil }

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
            let connected: PickerSession
            if let connection {
                connected = try await connection.openPickerSession()
            } else {
                connected = try await PickerSession.connect()
            }
            try Task.checkCancellation()
            await session?.discardPendingBatch()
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

    func discoverCameras() async {
        guard !scanning, !connecting, connection?.state != .connected else { return }
        scanning = true
        connectionError = nil
        defer { scanning = false }
        let transport = bluetooth ?? MacBluetoothTransport()
        bluetooth = transport
        do {
            cameras = try await transport.discover()
            if let saved = UserDefaults.standard.string(forKey: "rememberedCameraID"),
               let id = UUID(uuidString: saved),
               !cameras.contains(where: { $0.id == id }) {
                cameras.append(BluetoothCamera(id: id, name: "Remembered Ricoh GR"))
            }
        } catch {
            connectionError = error.localizedDescription
        }
    }

    func connectCamera(_ camera: BluetoothCamera, automaticWiFi: Bool) {
        guard !connecting, let bluetooth, connection?.state != .connected else { return }
        connecting = true
        connectionError = nil
        previewTask?.cancel()
        connectionTask = Task {
            await previewTask?.value
            await session?.discardPendingBatch()
            session = nil
            captures = []
            previews = [:]
            failedPreviews = []
            selected = []
            defer { connecting = false }
            do {
                let wifi = MacWiFiTransport()
                if automaticWiFi {
                    do { try await wifi.requestNetworkAccess() }
                    catch ConnectionError.manualWiFiRequired {
                        // Continue with Bluetooth and offer manual network joining.
                    }
                }
                if let previous = connection { try await previous.disconnect() }
                let managed = RicohConnection(ble: bluetooth, wifi: wifi)
                connection = managed
                try await managed.connect(to: camera, wake: true, automaticWiFi: automaticWiFi)
                if managed.state == .connected {
                    UserDefaults.standard.set(camera.id.uuidString, forKey: "rememberedCameraID")
                    await load()
                }
            } catch {
                connectionError = error.localizedDescription
            }
        }
    }

    func finishManualConnection(_ camera: BluetoothCamera) {
        guard !connecting, let connection else { return }
        connecting = true
        connectionError = nil
        connectionTask = Task {
            defer { connecting = false }
            do {
                try await connection.finishManualConnection()
                UserDefaults.standard.set(camera.id.uuidString, forKey: "rememberedCameraID")
                await load()
            } catch { connectionError = error.localizedDescription }
        }
    }

    func close() async {
        previewTask?.cancel()
        transferTask?.cancel()
        connectionTask?.cancel()
        await previewTask?.value
        await transferTask?.value
        await connectionTask?.value
        await session?.discardPendingBatch()
        previewTask?.cancel()
        await previewTask?.value
        if let connection {
            do { try await connection.disconnect() }
            catch {
                connectionError = error.localizedDescription
                let alert = NSAlert()
                alert.messageText = "Reconnect Wi-Fi"
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
        connection = nil
    }

    func disconnectCamera() async {
        await close()
        session = nil
        captures = []
        previews = [:]
        selected = []
    }

    private func startPreviews() {
        guard let session else { return }
        let pending = captures.filter { previews[$0.id] == nil }
        previewTask = Task { [weak self] in
            for capture in pending {
                guard !Task.isCancelled else { return }
                do {
                    let image = try await session.previewImage(captureID: capture.id)
                    guard !Task.isCancelled else { return }
                    if let image {
                        self?.previews[capture.id] = image
                        self?.failedPreviews.remove(capture.id)
                    } else {
                        self?.failedPreviews.insert(capture.id)
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.failedPreviews.insert(capture.id)
                    if error is ConnectionError || error is URLError || (error as? CameraError) == .cameraChanged {
                        self?.error = "Camera connection interrupted. Reconnect and refresh to resume previews. \(error.localizedDescription)"
                        return
                    }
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
        retrying = false
        total = selectedFileCount
        let ids = selected
        let format = format
        let id = UUID()
        transferID = id
        previewTask?.cancel()
        transferTask = Task { [self] in
            await previewTask?.value
            defer { staging = false }
            do {
                let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("GRImport/Imports")
                let batch = try await session.stage(captureIDs: ids, format: format, into: root, resumeInterrupted: true, onProgress: { done, count in
                    await MainActor.run {
                        self.progress = done
                        self.total = count
                        self.fileBytes = 0
                        self.fileTotal = nil
                        self.retrying = false
                    }
                }, onFileProgress: { index, bytes, expected in
                    Task { @MainActor in
                        guard self.staging, self.transferID == id, self.progress == index else { return }
                        self.fileBytes = max(self.fileBytes, bytes)
                        self.fileTotal = expected
                        self.retrying = false
                    }
                }, onRetry: { _ in
                    await MainActor.run {
                        self.fileBytes = 0
                        self.fileTotal = nil
                        self.retrying = true
                    }
                })
                staged = batch
                if let index = CommandLine.arguments.firstIndex(of: "--result-file"),
                   CommandLine.arguments.indices.contains(index + 1) {
                    let result = URL(fileURLWithPath: CommandLine.arguments[index + 1])
                    try Data(batch.path.utf8).write(to: result, options: .withoutOverwriting)
                    // Finish the transfer task before the application's async
                    // termination hook waits for the connection cleanup.
                    Task { [weak self] in
                        await self?.transferTask?.value
                        NSApp.terminate(nil)
                    }
                }
            } catch where Task.isCancelled {
                // The interrupted batch is removed by the session.
            } catch {
                if await session.hasPendingBatch {
                    self.error = "Camera connection interrupted. Reconnect its Wi-Fi and select Continue to Lightroom to resume the remaining originals."
                } else if let networkError = error as? URLError, [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost].contains(networkError.code) {
                    self.error = "Camera connection interrupted. Reconnect its Wi-Fi and try again."
                } else {
                    self.error = error.localizedDescription
                    startPreviews()
                }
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
    @State private var showConnection = false
    @State private var tileFrames: [String: CGRect] = [:]
    @State private var swipe: SwipeSelection?
    @GestureState private var isSwiping = false
    private let gridSpace = "camera-thumbnail-grid"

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
                    Label(model.error == nil && !model.hasCameraSession ? "Connect your camera" : "No photos available", systemImage: "camera")
                } description: {
                    Text(model.error ?? (model.hasCameraSession ? "No photos found in camera storage." : "Connect over Bluetooth, or use the current Wi-Fi connection if you have already joined the camera network."))
                } actions: {
                    Button("Connect Camera") { showConnection = true }
                        .buttonStyle(.borderedProminent)
                    Button("Use Current Wi-Fi") { Task { await model.load() } }
                }
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(model.visible) { capture in
                            tile(capture)
                        }
                    }
                    .padding(16)
                    .overlay {
                        if let rectangle = swipe?.rectangle {
                            Rectangle()
                                .fill(Color.accentColor.opacity(0.12))
                                .overlay { Rectangle().strokeBorder(Color.accentColor, lineWidth: 1) }
                                .frame(width: max(rectangle.width, 1), height: max(rectangle.height, 1))
                                .position(x: rectangle.midX, y: rectangle.midY)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .coordinateSpace(name: gridSpace)
                    .onPreferenceChange(ThumbnailFrames.self) { tileFrames = $0 }
                }
                .disabled(model.staging)
            }
            Divider()
            footer
        }
        .sheet(isPresented: $showConnection) {
            ConnectionPanel(model: model)
        }
        .onChange(of: isSwiping) { _, active in
            if !active { swipe = nil }
        }
        .onChange(of: model.format) { _, _ in swipe = nil }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Label("Ricoh GR", systemImage: "camera")
                .font(.headline)
            if !model.captures.isEmpty {
                Text("\(model.visible.count) captures").foregroundStyle(.secondary)
            }
            Spacer()
            if model.connection?.state == .connected {
                Button("Disconnect") { Task { await model.disconnectCamera() } }
            } else {
                Button("Connect Camera") { showConnection = true }
            }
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
                                Image(decorative: image, scale: 1, orientation: .up).resizable().scaledToFit()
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
        .background {
            GeometryReader { geometry in
                Color.clear.preference(key: ThumbnailFrames.self, value: [capture.id: geometry.frame(in: .named(gridSpace))])
            }
        }
        .highPriorityGesture(selectionDrag(startingAt: capture.id))
        .accessibilityLabel("\(capture.name), \(capture.storage == .card ? "microSD" : "Internal storage")")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func selectionDrag(startingAt id: String) -> some Gesture {
        DragGesture(minimumDistance: 5, coordinateSpace: .named(gridSpace))
            .updating($isSwiping) { _, active, _ in active = true }
            .onChanged { value in
                guard !model.staging, !model.loading else { return }
                if swipe == nil {
                    swipe = SwipeSelection(startID: id, start: value.startLocation, selection: &model.selected)
                }
                swipe?.extend(to: value.location, frames: tileFrames, selection: &model.selected)
            }
            .onEnded { value in
                if !model.staging, !model.loading {
                    swipe?.extend(to: value.location, frames: tileFrames, selection: &model.selected)
                }
                swipe = nil
            }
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
                    Text(model.retrying ? "Retrying camera connection…" : "Connecting to the camera…").foregroundStyle(.secondary)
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

private struct ThumbnailFrames: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, latest in latest }
    }
}


struct ConnectionPanel: View {
    @Bindable var model: PickerModel
    @Environment(\.dismiss) private var dismiss
    @State private var selected: BluetoothCamera?
    @State private var automatic = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Connect a Ricoh GR IV").font(.title2.bold())
            if model.scanning {
                ProgressView("Looking for nearby cameras…")
                    .frame(maxWidth: .infinity, minHeight: 110)
            } else {
                List(model.cameras, selection: $selected) { camera in
                    Label(camera.name, systemImage: "camera").tag(camera)
                }
                .frame(height: 120)
                .disabled(model.connecting || model.connection?.state == .waitingForManualWiFi)
                if model.cameras.isEmpty {
                    Text("Keep Wireless Communication enabled on the camera. For a first connection, confirm the pairing request on the camera and Mac.")
                        .foregroundStyle(.secondary)
                }
            }
            Toggle("Join camera Wi-Fi automatically", isOn: $automatic)
                .disabled(model.connecting || model.connection?.state == .waitingForManualWiFi)
            if let connection = model.connection, connection.state == .waitingForManualWiFi {
                Text("Join \(connection.networkName ?? "the camera network") in the Mac’s Wi-Fi menu, then continue.")
                Button("Copy Wi-Fi Password") {
                    if let password = connection.manualWiFiPassphrase() {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(password, forType: .string)
                    }
                }
            } else if model.connecting, let state = model.connection?.state {
                ProgressView(status(state))
            }
            if let error = model.connectionError { Text(error).foregroundStyle(.secondary) }
            HStack {
                Button("Scan Again") { Task { await model.discoverCameras() } }
                    .disabled(model.scanning || model.connecting || model.connection?.state == .waitingForManualWiFi)
                Spacer()
                Button("Cancel") {
                    Task { await model.disconnectCamera(); dismiss() }
                }.keyboardShortcut(.cancelAction)
                Button(model.connection?.state == .waitingForManualWiFi ? "Continue" : "Connect") {
                    guard let selected else { return }
                    if model.connection?.state == .waitingForManualWiFi {
                        model.finishManualConnection(selected)
                    } else {
                        model.connectCamera(selected, automaticWiFi: automatic)
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selected == nil || model.connecting || model.scanning)
            }
        }
        .padding(20)
        .frame(width: 470)
        .task { await model.discoverCameras() }
        .onChange(of: model.connection?.state) { _, state in
            if state == .connected { dismiss() }
        }
        .interactiveDismissDisabled(model.connecting || model.connection?.state == .waitingForManualWiFi)
    }

    private func status(_ state: ConnectionState) -> String {
        switch state {
        case .connectingBluetooth, .reconnectingBluetooth: "Connecting over Bluetooth…"
        case .wakingCamera: "Waking camera…"
        case .activatingWiFi: "Activating camera Wi-Fi…"
        case .joiningWiFi: "Joining camera Wi-Fi…"
        case .verifying: "Verifying camera connection…"
        default: "Connecting…"
        }
    }
}
