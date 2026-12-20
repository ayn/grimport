# ADR 0001: Native import integration experiments

Status: proposed, pending hardware and Lightroom tests.

Use Swift for the camera client, with an interface independent of Finder, Lightroom, and connectivity. Start with manually joined WLAN and read-only HTTP. Phase 2 will first attempt a small loopback WebDAV-mounted read-only volume backed by the real photo client. This has a low setup cost on macOS and exercises actual filesystem reads and native import with minimal additional code. Measure open/read behavior, mount lifecycle, file sizes, simultaneous reads, camera disconnect, preview-driven transfers and actual copy/import checksums. Reject the approach if native Lightroom import is unreliable or the client fetches excessive data.

If that experiment fails, try FSKit with the current SDK's URL-resource support and then File Provider. The production choice depends on test evidence. If all virtual options fail, use a local staging directory and a small Lua plug-in selecting it through `triggerImportUI`. A plug-in may also be useful with a mounted volume to wake and connect the camera via the helper before presenting the native UI. No private import/tether API or custom photo browser is planned.

Phase 1 observation: the tested GR IV 1.21 ignores Range and does not implement HEAD for original files. A filesystem prototype must obtain length from `/info`, fetch the entire original at first access, coalesce concurrent requests for the same camera/storage/file, and serve random ranges from that completed cache. It must never return thumbnail bytes as original data. This makes measurement of Lightroom's preview-driven full-file fetches especially important.

Success requires a separate Lightroom test catalog, actual GR IV files, Finder and Lightroom browsing, and checksum comparison with an independently acquired original. Record exact tested versions. Phase 1 completion does not establish native import compatibility.
