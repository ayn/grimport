import Foundation
import GRImportCore

enum UsageError: Error { case invalidArguments; case noRawFile }

func showUsage() {
    print("""
    grimport-diag ping
    grimport-diag info
    grimport-diag list <in|sd1>
    grimport-diag metadata <in|sd1> <directory> <filename>
    grimport-diag range <in|sd1> <directory> <filename>
    grimport-diag download <in|sd1> <directory> <filename> <local-directory>
    grimport-diag thumbnail <in|sd1> <directory> <filename> <local-directory>
    grimport-diag sample <in|sd1> <local-directory>

    Join the camera's Wi-Fi before running a command. Files remain on this Mac.
    """)
}

func parseStorage(_ value: String) throws -> Storage {
    guard let storage = Storage(rawValue: value) else { throw UsageError.invalidArguments }
    return storage
}

func describe(_ receipt: TransferReceipt) {
    print("\(receipt.file.lastPathComponent): \(receipt.bytes) bytes in \(String(format: "%.2f", receipt.seconds)) s")
    print("SHA-256: \(receipt.sha256)")
    if let expected = receipt.expectedBytes { print("Content-Length: \(expected)") }
    if let expected = receipt.metadataBytes { print("Camera metadata size: \(expected)") }
}

func info(_ data: Data, printValues: Bool) throws {
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw CameraError.invalidResponse
    }
    print("Response keys: \(object.keys.sorted().joined(separator: ", "))")
    if printValues {
        let allowlist = ["model", "modelName", "firmware", "firmwareVersion", "manufacturer", "battery", "batteryLevel"]
        for key in allowlist {
            if let value = object[key] as? String { print("\(key): \(value)") }
            if let value = object[key] as? NSNumber { print("\(key): \(value)") }
        }
    }
}

func run(_ arguments: [String]) async throws {
    let client = CameraClient()
    switch arguments.first {
    case "ping" where arguments.count == 1:
        try await client.ping()
        print("Camera reachable")
    case "info" where arguments.count == 1:
        try await info(client.properties(), printValues: true)
    case "list" where arguments.count == 2:
        let storage = try parseStorage(arguments[1])
        let photos = try await client.list(storage)
        for photo in photos { print("\(photo.directory)/\(photo.filename)") }
        print("\(photos.count) files in storage \(storage.rawValue)")
    case "metadata", "range", "download", "thumbnail":
        let command = arguments[0]
        let isDownload = command == "download" || command == "thumbnail"
        guard arguments.count == (isDownload ? 5 : 4) else { throw UsageError.invalidArguments }
        let photo = try Photo(storage: parseStorage(arguments[1]), directory: arguments[2], filename: arguments[3])
        if isDownload {
            let destination = URL(fileURLWithPath: arguments[4], isDirectory: true)
            describe(try await client.download(photo, variant: command == "thumbnail" ? .thumbnail : .original, into: destination))
        } else if command == "metadata" {
            try await info(client.metadata(photo), printValues: false)
        } else {
            let result = try await client.probeRange(photo)
            print("HTTP \(result.status), \(result.bytes) bytes, Content-Range: \(result.contentRange ?? "absent"), partial read: \(result.supported)")
        }
    case "sample" where arguments.count == 3:
        let storage = try parseStorage(arguments[1])
        let directory = URL(fileURLWithPath: arguments[2], isDirectory: true)
        let photos = try await client.list(storage)
        guard let raw = photos.first(where: { $0.filename.lowercased().hasSuffix(".dng") }) else { throw UsageError.noRawFile }
        describe(try await client.download(raw, into: directory))
        let stem = (raw.filename as NSString).deletingPathExtension
        let jpeg = photos.first { $0.directory == raw.directory && $0.filename.lowercased() == (stem + ".jpg").lowercased() }
            ?? photos.first { $0.filename.lowercased().hasSuffix(".jpg") }
        if let jpeg { describe(try await client.download(jpeg, into: directory)) }
    default: throw UsageError.invalidArguments
    }
}

do {
    try await run(Array(CommandLine.arguments.dropFirst()))
} catch UsageError.invalidArguments {
    showUsage()
    exit(2)
} catch UsageError.noRawFile {
    print("No DNG found in the selected storage.")
    exit(1)
} catch {
    print("Diagnostic failed: \(error.localizedDescription)")
    exit(1)
}
