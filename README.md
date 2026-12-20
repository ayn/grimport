# GRImport

Wireless Ricoh GR photo import for macOS and Lightroom Classic. The goal is a camera source that appears in Lightroom's own Import dialog, with the same file bytes and workflow as a memory card.

**Development status:** Phase 2 diagnostic prototype. Wireless originals, thumbnails, metadata, and storage enumeration have been tested on a GR IV running firmware 1.21; the wireless DNG and JPEG matched independent microSD SHA-256 checksums. A native read-only WebDAV volume was browsed in Lightroom Classic 16.1 and a JPEG was successfully imported; Lightroom recognized the DNG as a duplicate. Live camera-backed mounting, a fresh DNG import, automated BLE connection and the menu bar application are subsequent milestones. See [research](docs/research.md), [architecture decision](docs/adr/0001-native-import-source.md) and [hardware tests](docs/hardware-testing.md) for the current evidence.

## Build the diagnostic

On a Mac with Xcode or a Swift 6 toolchain and macOS 14 or later:

```sh
swift test
swift build
```

Join the camera's Wi-Fi network manually. Keep Ethernet connected if available. Then run:

```sh
swift run grimport-diag ping
swift run grimport-diag info
swift run grimport-diag list in
swift run grimport-diag list sd1
```

Use a file from the listing for a small test (replace the example directory and filename):

```sh
swift run grimport-diag metadata sd1 100RICOH R0000001.DNG
swift run grimport-diag range sd1 100RICOH R0000001.DNG
swift run grimport-diag thumbnail sd1 100RICOH R0000001.DNG ~/Downloads/grimport-test
swift run grimport-diag download sd1 100RICOH R0000001.DNG ~/Downloads/grimport-test
```

Alternatively `swift run grimport-diag sample sd1 ~/Downloads/grimport-test` downloads one RAW and a JPEG from microSD, if present. Downloads are staged and validated against the camera's reported original size and the HTTP response before being published atomically, and existing files are protected from overwrite. The diagnostic prints local byte counts and SHA-256 values. Keep diagnostic output and test images private.

The HTTP client uses read-only requests, a fixed camera-local endpoint and no cloud services. Phase 1 does not install a Lightroom plug-in or filesystem extension. Images and release packaging will be added as real, tested application milestones are reached.

## Native volume experiment

The Phase 2 diagnostic can mount explicitly selected, already verified local originals as a read-only loopback WebDAV volume. Run `swift run grimport-dav /path/to/original.DNG /path/to/original.JPG` and mount the printed session URL with macOS `mount_webdav -S -v "RICOH GR IV" -o rdonly <url> <existing-empty-directory>`. The server must remain running while mounted. Eject the volume before stopping the diagnostic. No camera files are changed. This is a small compatibility experiment for Finder and Lightroom, not yet the live camera-backed filesystem.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). MIT licensed, with no copied third-party source.
