import Foundation
import GRImportCore

// Supply only explicitly selected, verified originals. No directory traversal or camera writes.
let files = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0) }
do {
    let volume = try DAVVolume(files: files)
    let server = try DAVServer(volume: volume)
    let port = try await server.start()
    let address = "http://127.0.0.1:\(port)\(volume.root)"
    try FileHandle.standardOutput.write(contentsOf: Data((address + "\n").utf8))
    while !Task.isCancelled { try await Task.sleep(for: .seconds(1)) }
    server.stop()
} catch {
    print("Read-only WebDAV diagnostic failed: \(error.localizedDescription)")
    exit(1)
}
