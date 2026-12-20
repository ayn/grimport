# Development guide

- Use a feature branch and PR; never push directly to main. Keep changes incremental and test on macOS. Do not store credentials, serial numbers, Wi-Fi details, real photos, GPS, or real catalog data in Git.
- Follow the phase gates in `docs/research.md` and `docs/adr/0001-native-import-source.md`. Verify the GR IV protocol on actual hardware, and establish native Lightroom import compatibility before building the production UI. Use documented Adobe SDK interfaces only.
- Swift for native code, Lua for an optional Lightroom plug-in. Keep protocol code independent of connectivity and filesystem integration. No third-party runtime dependencies, privileged drivers, kernel extensions, or camera firmware changes.
- Camera storage is read-only. Validate path components, file sizes, responses and downloads. Never return thumbnail bytes for a requested original; preserve original bytes and use atomic local publication. Treat each storage and camera as distinct. Keep credentials in Keychain and diagnostics redacted.
- Use red/green regression tests for behavioral changes and run `swift test` before PRs. Synthetic fixtures and real hardware tests serve different purposes; record actual firmware, OS and Lightroom versions and mark untested paths explicitly.
- Do not publish releases, signing credentials, or submit to Adobe without the owner's approval.
