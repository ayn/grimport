# Changelog

## Unreleased

- Initial research and proposed architecture for native Lightroom import.
- Read-only Swift camera HTTP diagnostic for enumeration, original and thumbnail transfers, metadata and Range testing.
- Unit tests for storage identity, request construction, path validation and download validation.
- Verified GR IV firmware 1.21 wireless RAW/JPEG transfer, including matching SHA-256 against the actual card. Use `sd1` for its microSD card and check original sizes against per-file camera metadata.
