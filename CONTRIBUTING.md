# Contributing

The package is built with Swift 6 and Apple frameworks. Run `swift test` and `swift build` on macOS. Pull requests should include a focused regression test for changed behavior and record relevant hardware checks separately. Use synthetic responses and synthetic files in tests. Keep real camera photos, serial numbers, filenames, network credentials and catalog data out of the repository and PRs.

Use published protocol observations as references and write original implementation. Review any proposed dependency's license before including it. Camera writes and private Adobe APIs are outside the diagnostic scope. Report findings with sanitized response shapes, firmware versions, byte counts, and reproducible steps.
