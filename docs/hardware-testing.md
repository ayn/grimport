# Hardware validation

## Target and initial observations

The development host is an Apple Silicon Mac with macOS 27.3 and Lightroom Classic 16.1. The Swift package builds on this host with Swift 6.4. Actual Ricoh GR IV connectivity, firmware, photos and Lightroom imports remain unverified until the owner enables the camera network.

## Phase 1 checklist

- [ ] Manually connect to camera WLAN; verify the route is through Wi-Fi and Ethernet stays active where available.
- [ ] Read model and firmware, enumerate internal and card storage separately, inspect per-photo metadata. Do not record serial numbers, MAC addresses or GPS.
- [ ] Save one original DNG and JPEG plus separate thumbnail, inspect sizes and file signatures.
- [ ] Compare SHA-256 to the same files copied via USB or card access; report matching or mismatching bytes.
- [ ] Probe 1024-byte Range, record status, Content-Range and actual byte count.
- [ ] Record transfer rate, storage-path collision behavior, timestamp semantics, and disconnect/cancel behavior.

Use an isolated folder outside the repository. Never send test images or their private metadata to public services. The camera network must be manually enabled for the first HTTP test; BLE-assisted wake and Wi-Fi connection are subsequent validation steps.

## Phase 2 checklist

Use a separate scratch Lightroom catalog, distinct from the normal catalog. Mount a small read-only virtual volume and select it in native Import. Measure how many original bytes Lightroom reads to show its thumbnail grid. Verify a full RAW and JPEG import using Copy and compare checksums. Repeat simultaneous reads, cancellation, unmount and unexpected camera disconnect. Record results before implementing production UI.
