# GRImport

Wireless Ricoh GR photo import for macOS and Lightroom Classic. The goal is a camera source that appears in Lightroom's own Import dialog, with the same file bytes and workflow as a memory card.

**Why wireless?** The GR IV’s tiny microSD card is fiddly to remove and reinsert, and the camera also has built-in storage. Importing over Wi-Fi lets you leave the card in the camera and bring both storage locations into your usual Lightroom workflow. USB-C is a good choice for bulk transfers. Wireless is especially handy for a few photos at a time.

**Development status:** camera and native import proof of concept, with a fast thumbnail picker prototype. Wireless originals, thumbnails, metadata, and storage enumeration have been tested on a GR IV running firmware 1.21; the wireless DNG and JPEG matched independent microSD SHA-256 checksums. A native read-only WebDAV volume was browsed in Lightroom Classic 16.1 and a JPEG was successfully imported; Lightroom recognized the DNG as a duplicate. A camera-backed mount and Bluetooth-assisted connection prototype are implemented. A fresh native DNG import, hardware validation of automated Bluetooth and Wi-Fi, and the menu bar application remain pending. See [research](docs/research.md), [architecture decision](docs/adr/0001-native-import-source.md) and [hardware tests](docs/hardware-testing.md) for the current evidence.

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


### Live GR IV volume experiment

Join the camera Wi-Fi manually, then run `swift run grimport-dav --live`. The diagnostic indexes the camera's DNG and JPEG files and prints a loopback WebDAV URL. Mount it using the same read-only macOS command above. For a faster preview grid, use `swift run grimport-dav --live --raw-only --latest 10` to expose the ten newest captures as DNGs. Use `--jpeg-only` for JPEGs or omit the format flag to keep RAW+JPEG pairs together. Without a recent limit, all matching photos are visible. Internal memory and microSD are separate folders (`in/DCIM` and `sd1/DCIM`). Open the mounted folder in Finder or use Lightroom Classic's Import Source panel to add the network volume. Use Copy to import.

The GR IV ignores HTTP Range requests, so the first read of each original downloads and validates the entire file. Subsequent reads are served from a per-mount disk cache, including overlapping requests for the same original. The completed cache targets 2 GiB with least-recently-used eviction; simultaneous transfers can temporarily exceed that amount. Cached data stays local. Fully cached files remain readable during a temporary connection interruption; uncached reads fail and can be retried. Eject the mount before switching cameras or terminating the helper. A new mount creates a fresh catalog snapshot and cache. The diagnostic exposes snapshot time as the filesystem timestamp; embedded file metadata is preserved. A physical GR IV test indexed 192 originals and concurrent mounted DNG/JPEG reads matched independently acquired originals; subsequent reads reused the cache. Lightroom preview browsing of the full card triggered more than 1 GB of original downloads. The camera provides small separate thumbnails, but the native Import dialog reads the original files through the filesystem. The recent-capture and format filters reduce wireless traffic without changing file content. Fresh RAW import from the live mount and filtered Lightroom import performance remain to be verified.


### Thumbnail picker and Lightroom plug-in prototype

The full-card live volume is useful for testing filesystem compatibility, but Lightroom preview generation can require gigabytes of camera transfers. The picker uses the separate camera JPEG thumbnail endpoint, lets you select captures and a RAW/JPEG format, and downloads only selected originals into a new private local batch. Previews apply embedded EXIF orientation, or the camera’s per-photo orientation when the thumbnail omits it. This needs only the small thumbnail and optional metadata request. Lightroom retains its native Import dialog and standard copy, organization, duplicate and develop settings.

On macOS, build the local proof of concept:

```sh
scripts/build-picker-poc
```

In Lightroom Classic, open File > Plug-in Manager, choose Add and select the generated `.build/GRImport.lrplugin` bundle. Use File > Plug-in Extras > Import from Ricoh GR, choose Connect Camera to discover or reconnect to a remembered GR IV, or use the current Wi-Fi connection if you already joined it manually. Click individual captures, or click and drag from an unselected capture to select every thumbnail in the selection rectangle. Drag from a selected capture to deselect within the rectangle. Select Continue to Lightroom. In native Import, enable Include Subfolders if needed and use Copy. The completed batch remains in `~/Library/Application Support/GRImport/Imports/` until you remove it after a successful Copy import. If a transfer is interrupted by a network error, reconnect to camera Wi-Fi and select Continue to Lightroom again with the same selection. During the open picker session, completed and validated originals are retained in a hidden partial batch and only the remaining files are downloaded. Closing the helper or cancelling the import removes the partial batch; abrupt termination can leave a hidden partial folder.

The helper can also be launched directly from the generated plug-in bundle. It will reveal the completed batch in Finder if opened outside Lightroom. The current build is ad-hoc signed for local testing. The connection prototype requests Bluetooth permission and, for automatic Wi-Fi association, macOS location authorization to read network names. It does not read or store geographic location. An explicit Connect action can wake the camera, activate its access point, retrieve the fresh Wi-Fi password and try to join it. Automatic association retries up to four times while the original network remains selected, allowing time for the camera access point to appear. If network identification is unavailable or association fails, the helper holds Bluetooth open while you join manually. The camera identity is checked before importing. The helper attempts to restore the previous Wi-Fi network on disconnect if it changed the association and the camera network is still selected. Manual reconnection may be needed. A remembered Bluetooth identifier is stored locally; the Wi-Fi password is held in memory for the connection and can be copied on request. The helper retries transient original transfer errors, keeps partial originals private and stops preview loading on connection failure.

Automated connection and restoration pass synthetic tests but have not yet been verified together on the physical GR IV. Public distribution and a real end-to-end plug-in import remain pending.
