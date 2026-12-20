import Foundation
import GRImportCore

enum UsageError: Error { case missingFiles }


do {
    let arguments = Array(CommandLine.arguments.dropFirst())
    let volume: DAVVolume
    if arguments == ["--live"] {
        volume = try await DAVVolume.live(client: CameraClient(), onIndexed: { count in
            try? FileHandle.standardError.write(contentsOf: Data("Indexed \(count) originals; no originals fetched yet.\n".utf8))
        }, onTransfer: { bytes, seconds in
            let message = "Fetched \(bytes) bytes in \(String(format: "%.2f", seconds)) s\n"
            try? FileHandle.standardError.write(contentsOf: Data(message.utf8))
        })
    } else {
        guard !arguments.isEmpty else { throw UsageError.missingFiles }
        volume = try DAVVolume(files: arguments.map { URL(fileURLWithPath: $0) })
    }
    let server = try DAVServer(volume: volume)
    let port = try await server.start()
    let address = "http://127.0.0.1:\(port)\(volume.root)"
    try FileHandle.standardOutput.write(contentsOf: Data((address + "\n").utf8))
    while !Task.isCancelled { try await Task.sleep(for: .seconds(1)) }
    server.stop()
} catch {
    try? FileHandle.standardError.write(contentsOf: Data("Read-only WebDAV diagnostic failed: \(error.localizedDescription)\n".utf8))
    exit(1)
}
