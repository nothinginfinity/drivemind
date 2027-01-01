# DriveMind v0.1 — native iOS + App Intents prototype

Local-first iPhone app for chatting with a user-approved external drive folder using Apple's on-device `FoundationModels`, a hardened security-scoped drive layer, and a local SQLite FTS5 index. Distilled excerpts can be handed off via Share Sheet / Shortcuts — the drive itself is never uploaded.

## Highlights
- **Hardened drive layer**: background-actor I/O, balanced security-scoped start/stop, bookmark retained when the SSD is unplugged, explicit **Reconnect**, Unicode/case-safe path confinement, symlink rejection (`O_NOFOLLOW` + metadata), bounded UTF-8 reads (16,384 bytes).
- **Local FTS5 index**: recursive metadata + text indexer in the app container (`.txt` `.md` `.json` `.csv` `.log`, bounded PDFKit extraction for `.pdf`), with progress / cancel / re-index.
- **On-device chat tools**: `list_folders`, `search_filenames`, `search_text`, `read_file_excerpt`.
- **App Intents**: `SearchDriveIntent`, `ReadFileExcerptIntent`, `BuildDistilledBundleIntent` + Shortcuts provider.
- **TestFlight-ready metadata**: bundle ID `com.jarededwards.drivemind`, display name `DriveMind`, version `0.1.0` (1), App Icon, launch screen, export-compliance key.

## Unsigned CI (macOS 26 / Xcode 26)
```sh
brew install xcodegen
xcodegen generate --spec apps/ios/DriveMindR1a/project.yml --project apps/ios/DriveMindR1a
xcodebuild -project apps/ios/DriveMindR1a/DriveMindR1a.xcodeproj \
  -scheme DriveMindR1a -configuration Debug -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
xcodebuild test -project apps/ios/DriveMindR1a/DriveMindR1a.xcodeproj \
  -scheme DriveMindR1a -destination 'platform=iOS Simulator,name=iPhone 16' \
  CODE_SIGNING_ALLOWED=NO
```

Workflows:
- `.github/workflows/ios-r1a.yml` — PR compile + unit tests on `macos-26`
- `.github/workflows/ios-testflight.yml` — manual signed upload (Environment `testflight`)

See `docs/TESTFLIGHT_SETUP.md` for App Store Connect + GitHub secret setup.

## Privacy boundary
Local only • no automatic upload • no MCP relay of drive contents. Only user-selected distilled bundles leave the device through Share Sheet or Shortcuts.
