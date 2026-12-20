# Hardware validation

## Target and initial observations

The development host is an Apple Silicon Mac with macOS 27.3 and Lightroom Classic 16.1. The Swift package builds on this host with Swift 6.4.

December 20, 2026: a real RICOH GR IV on firmware 1.21 was discovered and connected in pairing mode using an exploratory CoreBluetooth diagnostic. The model and firmware characteristics matched the documented community UUIDs. With the camera already awake, power read as `1`, operation mode as `3`, and WLAN network type as `0`. Writing byte `1` to the WLAN characteristic was acknowledged; the next read returned `1`. Both the SSID and passphrase were readable using the documented UUIDs (values deliberately omitted). The initial CoreWLAN association failed, so no original transfer has been verified yet. Subsequent BLE connections advertised the camera but stalled before discovery despite the existing pairing. Investigate the reconnect lifecycle and user authorization for Wi-Fi scan/association before adding automation. Waking a powered-off camera is still untested.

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
