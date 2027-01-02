# DriveMind v0.2 — native iOS + App Intents

Local-first iPhone app for chatting with a user-approved external drive folder using Apple's on-device `FoundationModels` (~3B), optional BYOK Cloud Brain tool-calling, a hardened security-scoped drive layer, and a local SQLite FTS5 index. Distilled excerpts can be handed off via Share Sheet / Shortcuts / **Send to Slop Chat** — the drive itself is never uploaded.

## Highlights
- **Hardened drive layer**: background-actor I/O, balanced security-scoped start/stop, bookmark retained when the SSD is unplugged, explicit **Reconnect**, Unicode/case-safe path confinement, symlink rejection (`O_NOFOLLOW` + metadata), bounded UTF-8 reads (16,384 bytes).
- **Local FTS5 index**: streaming recursive metadata + text indexer in the app container (`.txt` `.md` `.json` `.csv` `.log`, ~256 KB capped FTS extraction, bounded PDFKit for `.pdf`). Batched SQLite commits, live progress, cancel keeps partial rows; skips dot/system/heavy folders on USB-C FileProvider volumes.
- **On-device chat**: each question gets fresh model sessions. The app plans the lookup, searches the index itself, and passes only short passages, sized to the phone's own context window (4K or 8K tokens). 3–4 metered tools per question; long files are summarized in parts; an overflow retries with less text.
- **Live drive map**: compact index summary in the Cloud Brain system prompt.
- **Chat UX**: interactive keyboard dismiss, tap-outside dismiss, keyboard Done toolbar, prompt chips, clickable file chips, Local / Cloud Brain toggle.
- **Slop Talk v2 handoff**: Settings / Connections stores base URL + Keychain bearer token; Bundle Drawer **Send to Slop Chat** POSTs distilled JSON to `/api/import/bundle`.
- **Distilled bundle items**: a one or two sentence summary of the whole file written on-device, the original file size, and an excerpt that ends at a heading or paragraph break.
- **Optional Cloud Brain (BYOK)**: OpenAI-compatible Chat Completions with the same local tools; only bounded tool outputs leave the device. API key in Keychain.
- **App Intents**: `SearchDriveIntent`, `ReadFileExcerptIntent`, `BuildDistilledBundleIntent` + Shortcuts provider.
- **TestFlight-ready metadata**: bundle ID `com.jarededwards.drivemind`, display name `DriveMind`, version `0.3.2` (build 24), App Icon, launch screen, export-compliance key.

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
Local only • no automatic upload • no MCP relay of drive contents. Only user-selected distilled bundles leave the device through Share Sheet, Shortcuts, or explicit Send to Slop Chat. Cloud Brain (when enabled) receives only bounded local tool outputs/excerpts.
