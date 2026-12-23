# Hardware validation

## Target and initial observations

The development host is an Apple Silicon Mac with macOS 27.3 and Lightroom Classic 16.1. The Swift package builds on this host with Swift 6.4.

December 20, 2026: a real RICOH GR IV on firmware 1.21 was discovered and connected in pairing mode using an exploratory CoreBluetooth diagnostic. The model and firmware characteristics matched the documented community UUIDs. With the camera already awake, power read as `1`, operation mode as `3`, and WLAN network type as `0`. Writing byte `1` to the WLAN characteristic was acknowledged; the next read returned `1`. Both the SSID and passphrase were readable using the documented UUIDs (values deliberately omitted). The initial CoreWLAN association failed. Subsequent BLE connections advertised the camera but stalled before discovery despite the existing pairing. Investigate reconnect lifecycle and Wi-Fi scan/association authorization before adding automation. Waking a powered-off camera is still untested.

The owner retrieved the existing passphrase and manually joined the AP on macOS. Ethernet remained accessible for remote testing and the camera route used the Mac's Wi-Fi interface. The Swift diagnostic received HTTP 200 from `/v1/ping`, confirmed the model/firmware and battery property from `/v1/props`, enumerated internal storage and the microSD card, and downloaded an original RAW+JPEG pair. Card storage was advertised as `sd1`; `sd` returned HTTP 400. The `/info` metadata sizes matched both wireless downloads. The diagnostic now validates the metadata size as well as HTTP content length. Private filenames, hashes and images are omitted from the report.

| Physical transfer | Bytes | Time | Observation |
|---|---:|---:|---|
| Original DNG | 32,144,903 | 3.38 s | TIFF-family RAW, metadata resolution 6192 × 4128 |
| Original JPEG | 13,830,919 | 1.27 s | JPEG, 6192 × 4128 |
| DNG thumbnail | 61,103 | 0.19 s | Separate 720 × 480 JPEG |
| Range `0-1023` | 32,144,903 | — | HTTP 200, no Content-Range; entire original |

`HEAD` returned HTTP 404. Per-file datetime is an ISO-style local timestamp without offset. An independent SHA-256 comparison against the corresponding files on the actual microSD card matched for both the DNG and JPEG, including exact byte counts. This confirms original embedded metadata is retained. The local file creation/modification times did not match the card's filesystem times. The card's FAT timestamps differed from its embedded local capture time by one or two seconds and the sample EXIF did not include a timezone offset. Consequently, exact card-level filesystem timestamps cannot be inferred from `/info`; future staging should use explicit camera timezone and capture-time semantics, or preserve any real filesystem timestamp provided by the camera.

## Phase 1 checklist

- [x] Manually connect to camera WLAN; verify the route is through Wi-Fi and Ethernet stays active where available.
- [x] Read model and firmware, enumerate internal and card storage separately, inspect per-photo metadata. Do not record serial numbers, MAC addresses or GPS.
- [x] Save one original DNG and JPEG plus separate thumbnail, inspect sizes and file signatures.
- [x] Compare SHA-256 to the same files copied via USB or card access; report matching or mismatching bytes.
- [x] Probe 1024-byte Range, record status, Content-Range and actual byte count.
- [ ] Record transfer rate, storage-path collision behavior, timestamp semantics, and disconnect/cancel behavior.

Use an isolated folder outside the repository. Never send test images or their private metadata to public services. The camera network must be manually enabled for the first HTTP test; BLE-assisted wake and Wi-Fi connection are subsequent validation steps.

## Phase 2 checklist

Use a separate scratch Lightroom catalog, distinct from the normal catalog. Mount a small read-only virtual volume and select it in native Import. Measure how many original bytes Lightroom reads to show its thumbnail grid. Verify a full RAW and JPEG import using Copy and compare checksums. Repeat simultaneous reads, cancellation, unmount and unexpected camera disconnect. Record results before implementing production UI.

December 20, 2026: a native macOS WebDAV mount (`mount_webdav -S -o rdonly -v ...`) accepted the loopback Swift server and enumerated a virtual DCIM directory containing the two independently verified Ricoh originals. Simultaneous DNG/JPEG reads from the mounted volume matched the local originals' SHA-256 checksums. The mount reported read-only and a test create failed with `EROFS`. This first test uses the verified local files as the backing store, so camera disconnect and lazy wireless reads require a subsequent connected-camera test. After ejecting the physical microSD card, the owner independently accessed the mounted volume from Lightroom Classic 16.1's native Import dialog and successfully imported the JPEG into their existing catalog. Lightroom recognized the DNG as already present in the catalog and prevented its duplicate import. This establishes native folder-source browsing, JPEG import, and DNG duplicate recognition with the virtual volume. A fresh DNG import and checksum of the resulting Lightroom destination file, preview read measurements, and live camera-backed import remain to be verified.


## Live camera-backed mount

The next experiment connects the native volume directly to the GR IV HTTP client. The metadata index is built before mounting, originals are downloaded only when requested, and validated bytes are cached within the mount session. Synthetic tests cover the real HTTP client through the volume, concurrent range reads, storage identity, retry after failure, snapshot length mismatches and eviction. The previous local-file mount remains available as a control.

Pending physical checks: run the live diagnostic with the GR IV's Wi-Fi active, verify storage listing and concurrent original reads through the mounted volume, import a fresh RAW in Lightroom, compare the resulting file to an independent source, record preview-triggered download count and bytes, and test cancellation and disconnect. Rejoin the same camera before retrying; a different camera or changed card requires a new mount. The live client now verifies the camera model and serial from /v1/props before and after indexing and uncached transfers. Strict in-flight disk limits, streaming large HTTP responses and cleanup after abrupt process termination remain production work.


December 20, 2026: the owner activated WLAN using GR WORLD and manually joined it on macOS. The live diagnostic indexed 192 originals on the GR IV firmware 1.21. The native read-only WebDAV mount enumerated all 192 files with zero original downloads. Concurrent mounted DNG/JPEG reads matched the previously independently card-verified originals exactly. The 32,144,903-byte DNG read took 3.92 s and the 13,830,919-byte JPEG read took 3.07 s. Subsequent full reads took approximately 0.18 s and 0.06 s, with no additional camera transfers. The physical camera reported a serial identifier via /v1/props; the follow-up implementation verifies identity without exposing it in logs. A synthetic regression demonstrates that an uncached read fails before requesting original bytes if another camera has replaced the mounted source.

Mac-only BLE reconnection remains unresolved. Both the camera and Mac retained their registered pairing, and BLE discovery succeeded even at approximately -45 dBm. Connection callbacks stalled before GATT service discovery despite a camera power cycle, a longer connection window, and using the original diagnostic app identity. The owner retained the existing pairing. The eventual Lightroom command is intended to use the Swift helper to wake and connect the camera, activate its WLAN, join the Mac to it, mount storage and open native Import.


### Lightroom preview traffic

During the real full-card Lightroom Import preview test, 53 additional original downloads (approximately 1.25 GB) were observed before the camera's Wi-Fi connection was interrupted. A previously cached DNG still matched independently verified bytes while the camera was offline. After the owner reconnected the camera WLAN, original transfers resumed and the full-volume diagnostic reached 81 downloads (1.93 GB, including the original two checksum samples). The owner reported that the native workflow works but thumbnails were too slow. The camera's dedicated thumbnail endpoint previously delivered a 61 KB preview in 0.19 s; the filesystem cannot substitute this JPEG for original DNG bytes. These results establish a practical limitation for full-card native browsing.

A separate live volume was mounted with `--raw-only --latest 10`, indexing only the ten newest DNG captures selected by camera-local capture date. All ten were visible and no JPEGs or original downloads occurred during enumeration. RAW/JPEG filters keep paired formats together when both are selected and use storage and directory identity to handle filename rollover. The original full-card mount remains available; the filtered Lightroom timing is pending. If small native batches remain too slow, evaluate a minimal thumbnail preselection step backed by the real camera thumbnail endpoint followed by native Lightroom Import of the selected original files. Keep Lightroom's copy, duplicate detection, destination and development options.


The full-volume experiment eventually recorded 115 successful original transfers totaling 2.90 GB and the ten-RAW filtered volume fetched all ten originals (333.5 MB). The owner reported that Lightroom appeared to crash; no causal claim is made. They selected the thumbnail preselection workflow. The SwiftUI helper and local plug-in bundle build successfully and the helper launches on macOS. The new camera session tests verify separate thumbnail reads, selected original staging, rejection of unknown selections, and failure cleanup. Camera Wi-Fi was offline when the helper was launched; physical thumbnail rendering, staging and the Lightroom plug-in handoff remain to be verified together.


### Single-original wireless reliability

After the owner reported a slow single-RAW transfer in the picker, the Mac retained its camera-network address but camera HTTP and ICMP requests timed out. No original had reached the private staging batch. After reconnecting, the same 32,144,903-byte DNG completed using the standalone HTTP diagnostic in 130.20 s and matched the previous independent original. A second direct HTTP attempt, capped at 60 s, received 8,572,216 bytes before timing out with the camera endpoint again unavailable. These results are independent of Lightroom and substantially worse than the earlier 3.38 s transfer. The root cause of the unstable connection remains unverified.

The picker now reports received and expected bytes per original in addition to completed-file count. A real loopback HTTP test verifies intermediate progress during an intentionally delayed transfer. Each camera request explicitly uses a 15-second inactivity timeout; a progressing download may take longer. The user can reconnect and retry after a network error. This improves observability and failure handling; reliable camera WLAN throughput still requires physical testing.


### Persistent connection prototype

December 20, 2026: the Bluetooth/WLAN coordinator, native macOS transports and picker integration were built on Apple Silicon with macOS 27.3 and Swift 6.4. The synthetic full suite exercises the explicit wake sequence, WLAN ownership and network restoration, camera identity mismatch, manual association, cancellation, BLE recovery and interrupted original retry. The passive scan of the locally signed helper completed with zero cameras, CoreBluetooth state unknown (0) and authorization not determined (0). No camera connection or wake was attempted by that scan. The camera WLAN was not reachable at the time. Hardware testing of the new lifecycle, including the status WebSocket, automatic association and restoration, is pending an authorized Mac session and an available camera.

Repeat the single-original benchmark with the same DNG and JPEG in the manual HTTP diagnostic and managed helper. Use the same camera location and storage. Record elapsed time, validated byte count, SHA-256 match, connection interruptions and retry count. Then try ten selected originals and a native Lightroom Copy import, and check that the previous Wi-Fi network is restored after disconnect. Keep individual image metadata and network credentials private.


### Thumbnail orientation

December 23, 2026: ImageIO and the camera metadata fallback were tested against synthetic asymmetric JPEGs covering all eight EXIF orientation values, including mirrored orientations, absent metadata and invalid orientation values. A mock camera test verifies the metadata request uses the selected photo's storage and never requests original bytes; embedded orientation avoids the extra metadata request. A previously downloaded landscape GR IV thumbnail had no embedded orientation tag. The community [Ricoh protocol schema](https://github.com/Nielk74/ricoh-gr3-android/blob/main/research/references/ricoh-wireless-protocol/openapi.yaml) describes the per-photo orientation field using EXIF values 1–8. The camera was offline during this change, so the orientation of a real portrait GR IV thumbnail and the per-photo metadata fallback still need physical validation.

### Disconnected picker launch

Regression check: with the camera off and the Mac on its normal network, launch the helper from Finder or Lightroom. The picker should immediately offer Connect Camera and Use Current Wi-Fi without reading storage. Connect Camera should start Bluetooth discovery, while Use Current Wi-Fi should explicitly attempt the HTTP connection. Once a camera is connected, an empty storage listing should report that no photos were found.

December 23, 2026: macOS Bluetooth logs showed repeated link encryption failures. After clearing the old pairing on both ends, the camera accepted the BLE connection but rejected discovery of the requested camera information service. The transport had mistakenly used the Bluetooth device-name characteristic UUID in the primary service list. Corrected the service UUID and added a red/green profile regression test. The full 38-test suite passed on the Mac. Physical wake and WLAN association are still under test.

With the corrected service UUID, the real camera completed service and characteristic discovery, displayed the macOS pairing prompt, and acknowledged Wi-Fi activation. Automatic Wi-Fi association failed and the helper returned to its Connect button after releasing Bluetooth. A red/green regression now covers retaining the BLE connection and camera AP for manual network joining after an automatic association failure, with cancellation still cleaning up. The full 40-test suite passed. Actual automatic association and full import remain unverified.

On the next clean pairing attempt, the initial protected model read displayed the macOS pairing prompt. The eight-second GATT read timeout canceled the connection; macOS reported pairing success 12 seconds after cancellation. The transport now allows 60 seconds for the initial model read, while other characteristic reads retain an eight-second timeout. The timing regression failed before the fix and the full 41-test suite passed afterward. A clean pairing and subsequent reconnect still require physical confirmation.

After extending the first read timeout, a clean pairing and Bluetooth-triggered WLAN activation succeeded. The camera AP appeared after a delay, and the owner manually joined it. The Mac obtained HTTP 200 through its Wi-Fi interface and the photo picker loaded. The transfer was later interrupted while the camera remained reachable from another process; the picker logs showed local network access prohibited. The helper had been rebuilt and ad-hoc re-signed during the existing session, which may have invalidated its permission. Future local builds should leave the installed helper untouched while an import is active. Automatic joining will retry four times; resumed transfers now retain only validated, complete originals within the same active picker session and publish the batch atomically only after all originals complete. Synthetic tests cover a late transfer interruption, a different selection, and another camera identity. Full hardware transfer and reconnection testing remain pending.
