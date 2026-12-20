# Research and feasibility

Status: Phase 0, December 2026. All camera protocol findings are hypotheses until verified on the target hardware. No source code from external projects is incorporated.

## Lightroom Classic

The [Adobe developer overview](https://developer.adobe.com/lightroom-classic/) describes export, publish, metadata, custom dialogs and menu extensions. The [SDK module index](https://lrc.mcor.dev/) and [catalog reference](https://lrc.mcor.dev/modules/LrCatalog.html) document import operations but do not expose a public import-source registration API. `LrTether` is a tethered-capture API, not a general import source provider. No private Adobe integration will be used.

The supported entry points are `LrCatalog:triggerImportUI(path)` (preselect a local directory), `triggerImportFromPathWithPreviousSettings(path)` (unattended import using saved settings), and `addPhoto(path)` (catalog registration of an existing file). The latter does not implement Lightroom's copy, rename or destination workflow. The first is the candidate for an optional menu plug-in after a usable source exists. If Lightroom accepts a mounted volume directly, the plug-in is a convenience bridge that can invoke the helper and wait for its mounted-path result. It must not assume a camera is already awake or block the Lightroom UI while connecting.

Prior art supports several distinct integration paths:

- [Cascable Transfer](https://www.cascable.app/help/transfer/copying/) downloads photos and uses a companion Lightroom plug-in for catalog integration.
- [Smart Shooter](https://smartshooter.com/v5/lightroom_plugin.html) and [Fujifilm's Tether Plugin](https://www.fujifilm-x.com/en-us/products/software/adobe-photoshop-lightroom-tether-plugin/) demonstrate native tether capture workflows. Their public documentation does not establish a public custom import-source contract.
- [CamRanger](https://camranger.com/knowledge-base/shoot-into-lightroom-or-capture-one/) transfers photos into a watched directory. This is a viable fallback; ordinary native import remains preferable for batch selection.

## Ricoh connectivity

The [GR IV manual](https://www.ricoh-imaging.co.jp/resources/english/support/man-pdf/gr-4_en.pdf) describes Wireless Communication, pairing, and app-controlled WLAN. A [GR IV investigation by Grid's developer](https://www.lucas.io/grid/making-of-grid/) reports that firmware 1.11 implements the same core BLE and HTTP protocol as GR III, with storage selection and removal of bulk metadata listing. This is strong prior evidence, with no assumption that it holds on each firmware.

BLE appears to be the control plane. Scan by advertised name (GR/RICOH/PENTAX), establish an OS-managed bond while the user confirms pairing, and read device information. Power (B58CE84C-0666-4DE9-BEC8-2D27B27B3211) and WLAN network type (9111CDD0-9F01-45C4-A2D4-E09E8FB0424D) are reported wake/AP controls. The WLAN service (F37F568F-9071-445D-A938-5441F2E82399) exposes SSID and passphrase characteristics; strings are reportedly NUL-padded UTF-8. Battery, model, firmware, and storage have individual characteristics. Confirm exact payload values, bond behavior, AP startup and sleep on the physical GR IV before enabling automatic writes. Only explicit user-initiated connection should wake/enable Wi-Fi during early tests. Never log credentials, MAC addresses, serial numbers, or GPS. CoreBluetooth handles discovery and macOS pairing; CoreWLAN association requires separate validation of permission, current network preservation and restoration over Ethernet.

GR III's public community GATT map reports power values 0/1/2 (off/on/sleep) and WLAN network type 0/1 (off/access point). RicohViewfinder's [GR IV HDF notes](https://github.com/sky18Dragon/RicohViewfinder/blob/main/README_EN.md) describe a generation-specific startup operation mode, AP gating until the camera is active, and additional WLAN parameters. The two reports differ in how similar the generations are. Record the actual characteristic UUIDs, properties and state transitions using CoreBluetooth before sending writes. An explicit Import command will eventually wake the camera, wait for an active mode, activate WLAN, join it, and then request native Import; application idle time should leave the camera alone.

The HTTP plane is reportedly at `http://192.168.0.1` over the camera AP. Read-only phase-one candidates:

| Request | Purpose / uncertainty |
|---|---|
| `GET /v1/ping` | Reachability |
| `GET /v1/props` | Model, firmware and properties; redact private fields |
| `GET /v1/photos?storage=in` and `?storage=sd1` | Verified on GR IV 1.21; `/v1/props` names the card `sd1`. `sd` returned HTTP 400 on this firmware. |
| `GET /v1/photos/<directory>/<filename>` | Original file; test whether storage query is honored for colliding paths |
| `?size=thumb` / `?size=view` | Thumbnail / screen JPEG distinct from original |
| `GET /v1/photos/<directory>/<filename>/info` | Per-item metadata, may contain GPS |
| HTTP `Range: bytes=0-1023` | GR IV 1.21 returned HTTP 200, the complete DNG, and no Content-Range. Do not infer range support from Accept-Ranges. |

The physical GR IV 1.21 test retrieved original files and a separate thumbnail. Per-file metadata reports exact byte size, pixel resolution, and local datetime without a time-zone offset. HEAD on an original returned HTTP 404. Use metadata for directory attributes and cache complete originals for subsequent random reads when Range is unavailable. Preserve embedded timestamps as transferred; filesystem timestamp conversion needs an explicit camera time zone or a verified offset.

Sources: [GRsync](https://github.com/clyang/GRsync) (MIT), [GRsync-GR3-HDF](https://github.com/no-ra-inu/GRsync-GR3-HDF) (no declared license), [RicohViewfinder](https://github.com/sky18Dragon/RicohViewfinder) (GPL-3.0), [BLE protocol map](https://github.com/dm-zharov/ricoh-gr-bluetooth-api) (Unlicense), [GReat-Image-Downloader](https://github.com/adriantache/GReat-Image-Downloader) (license not identified by GitHub; no reuse). The sources are used as independent protocol observations. GRImport uses original Swift implementation and synthetic tests; no implementation from a GPL or unlicensed repository is included.

Neither device-finish operations nor settings changes are necessary for the read-only Phase 1 client. A storage identifier is part of a photo's identity. A DNG's header is a TIFF-family format; use contents as transferred, never preview data for original reads. Directory/file names must be safe single path components. The diagnostic records byte counts, elapsed time and SHA-256 locally. Timestamp semantics (timezone, creation/modification), byte size from metadata, transfer completion, Range, internal/card selection and sleep need physical verification.

## Filesystem candidates

| Approach | Fit / unknowns |
|---|---|
| FSKit | [Native user-space FS](https://developer.apple.com/documentation/fskit?language=o_9), proper volume semantics and random reads via a module. Apple's [URL passthrough example](https://developer.apple.com/documentation/FSKit/building-a-passthrough-file-system) establishes a useful starting point for modern macOS with path resources. Requires a host app and file system extension, `com.apple.developer.fskit.fsmodule`, signing, extension activation, sandbox/network evaluation, and a cache accessible from the extension. Verify the exact SDK deployment minima and entitlement distribution rules. Mount read-only; implement real file sizes, reads, lookup/readdir, cancellation and error paths. Finder and Lightroom need physical POC testing. |
| File Provider | [Replicated extension](https://developer.apple.com/documentation/FileProvider/replicated-file-provider-extension) provides Finder-visible storage and system-managed materialization/eviction. [Partial fetch](https://developer.apple.com/documentation/fileprovider/nsfileproviderpartialcontentfetching?changes=l_1) supports range reads by POSIX clients; coordinated or whole-file operations can materialize the entire file. Requires app extension, domain, entitlements/signing, capabilities forbidding edits, and explicit domain disconnect lifecycle. It may appear as a folder/location in Lightroom instead of a removable volume. Offline behavior and preview fetch cost require testing. |
| Loopback WebDAV | [Finder supports WebDAV](https://support.apple.com/en-us/guide/mac-help/mchlp1546/mac). Built-in mount tooling; no custom filesystem driver. A small local server can expose real file attributes, handle GET/HEAD/PROPFIND and reject modifying methods. Range behavior and macOS WebDAV cache/materialization are uncertain. Lightroom may accept the path as a mounted network source. Bind to loopback, use per-session authorization or a random session path, preserve file bytes, test mount/unmount and dropped connections. Browser/FSKit signing complexity is avoided for the POC. |
| Local staging | Real on-disk files are directly usable by Lightroom, Finder and other applications; works with normal path import. Downloads the entire selected batch before native preview and can consume space and battery. Use atomic publication into a per-camera/storage staging tree and preserve original file bytes. Optional plug-in selects the directory with `triggerImportUI`. |
| Custom photo UI | Last resort if the native import path cannot achieve reliable selection. No production browser planned. |

One open-source userspace driver such as macFUSE requires separate installation and potentially system-extension approval; it is outside the initial preferences. A privileged kernel component is out of scope. WebDAV provides the smallest first experiment because native macOS can mount it directly. FSKit has better control of filesystem semantics if WebDAV uses excessive caching or fails Lightroom import. File Provider is an additional experiment where Finder visibility and reliable materialization matter more than presenting a removable-looking volume. No choice is committed for production before testing.

## Signing and verification

Phase 1 uses a SwiftPM command-line binary built locally with Xcode/Swift; no driver, external runtime, cloud dependency, or installer. A production menu bar app requires purpose-specific Bluetooth and local-network usage descriptions, possible sandbox Bluetooth/network entitlements, Keychain storage, signed helper/extension boundaries and Developer ID signing/notarization. Apple [FSKit](https://developer.apple.com/documentation/FSKit) and [File Provider](https://developer.apple.com/documentation/fileprovider) requirements must be tested against the live SDK. Universal binaries can be considered during distribution. Adobe [Exchange packaging](https://blog.developer.adobe.com/en/publish/2022/07/lightroom-classic-plugin-support-for-the-adobe-exchange-for-creative-cloud) is deferred until the plug-in is needed. No release or marketplace submission without owner approval.


### Persistent Bluetooth and WLAN lifecycle

The [Grid developer's implementation account](https://www.lucas.io/grid/making-of-grid/) describes GR IV Bluetooth-assisted access point activation, Wi-Fi association, original downloads, persistent TCP keepalive and camera status over a WebSocket at /v1/changes. Grid also advertises RAW transfer. This supports testing a persistent connection with the stock camera. It does not establish that the status channel prevents camera sleep or improves throughput on macOS.

Apple's [CoreBluetooth connection API](https://developer.apple.com/documentation/corebluetooth/cbcentralmanager/connect%28_%3Aoptions%3A%29) does not time out connection attempts automatically. The prototype keeps one central manager alive, retains the peripheral through import, retrieves remembered peripherals by identifier, bounds connection and characteristic requests, and cancels and drains failed connections. It does not reset system pairing. The [CoreWLAN association API](https://developer.apple.com/documentation/corewlan/cwinterface/associate%28to%3Apassword%3A%29) and directed scan run outside the UI actor. The helper only attempts automatic association if the previous network is readable, uses the camera-reported SSID and password, and restores the network only while the camera remains selected. If macOS cannot disclose the network name, manual association is available without releasing Bluetooth. Network restoration using saved credentials requires hardware validation.

An explicit connection may wake the selected camera and activate its WLAN once it reports an active operation mode. The HTTP model and serial must match the Bluetooth identity. During import, the helper opens a passive status WebSocket alongside sequential original transfers and attempts bounded Bluetooth recovery after a dropped link, without waking the camera again. A transient HTTP failure can retry the current original twice; the camera ignores Range, so a retry begins at byte zero. Completed files in the still-private batch are preserved across these retries. No external camera client source was incorporated.

The next physical comparison should use the same RAW/JPEG pair from the same camera and storage, with an independent checksum, measuring the standalone diagnostic and the persistent helper. Record both rates, disconnects, BLE state, WLAN association and whether the status socket stays open. Repeat with ten originals before larger batches. Do not infer a successful reliability fix from synthetic tests or the earlier single fast transfer.
