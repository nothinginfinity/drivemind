# DriveMind v0.1 — TestFlight Setup (field-by-field)

This guide walks Jared through App Store Connect + GitHub Environment setup for the first TestFlight build of **DriveMind** (`com.jarededwards.drivemind`).

The upload workflow is `.github/workflows/ios-testflight.yml`. It is **manual only** (`workflow_dispatch`), runs on `macos-26` (Xcode 26 / iOS 26 SDK), and reads secrets exclusively from the GitHub Environment named **`testflight`**.

> Never paste the `.p8` private key, passwords, or certificates into chat, issues, PRs, or bot messages. Enter secrets only in the GitHub UI.

---

## 1. Prerequisites

| Item | Where | Notes |
|---|---|---|
| Apple Developer Program membership | [developer.apple.com/account](https://developer.apple.com/account) | Paid enrollment (US$99/yr typical) |
| Role | Account Holder or Admin preferred | Needed to create App Store Connect API keys that can cloud-sign |
| Team ID | Membership details | 10-character ID — **not** a secret; stored as a GitHub **variable** |
| Device | iPhone with TestFlight | Target proof device: iPhone 16 / iOS 27.2.1 (deployment target is iOS 26.0) |

---

## 2. Register the App ID / bundle ID

1. Open [Certificates, Identifiers & Profiles](https://developer.apple.com/account/resources/identifiers/list).
2. Click **+** → **App IDs** → Continue.
3. Type: **App**.
4. Description: `DriveMind`.
5. Bundle ID → **Explicit**: `com.jarededwards.drivemind`.
6. Capabilities: none required for v0.1 (no Push, no iCloud, no Associated Domains).
7. Register.

---

## 3. Create the App Store Connect app record

1. Open [App Store Connect → Apps](https://appstoreconnect.apple.com/apps).
2. Click **+** → **New App**.
3. Fill fields:

| Field | Value |
|---|---|
| Platforms | iOS |
| Name | `DriveMind` (must be unique in the store namespace; add a suffix temporarily if taken) |
| Primary Language | English (U.S.) or your preference |
| Bundle ID | Select `com.jarededwards.drivemind` |
| SKU | e.g. `drivemind-ios-001` (any unique string; not shown to users) |
| User Access | Full Access (or limit as you prefer) |

4. Create the app. You do **not** need App Store listing screenshots for internal TestFlight.

---

## 4. Create an App Store Connect API key

1. App Store Connect → **Users and Access** → **Integrations** → **App Store Connect API**.
2. Team Keys → **Generate API Key** (or +).
3. Fill fields:

| Field | Value |
|---|---|
| Name | `DriveMind-CI` |
| Access | **Admin** (required for Xcode automatic/cloud signing with `-allowProvisioningUpdates`) |

4. Generate.
5. Copy / save these three values:

| Secret / value | GitHub destination | Sensitivity |
|---|---|---|
| **Key ID** | Environment secret `ASC_KEY_ID` | Low |
| **Issuer ID** (page header) | Environment secret `ASC_ISSUER_ID` | Low |
| **Download API Key** (`.p8`) | Environment secret `ASC_KEY_P8` | **High — downloadable once** |

6. Store an offline backup of the `.p8` in your password manager, then delete it from Downloads after pasting into GitHub.
7. Note the creation date; revoke/rotate after the proof or on any suspected exposure.

---

## 5. Create the GitHub Environment `testflight`

1. GitHub repo → **Settings** → **Environments** → **New environment**.
2. Name (exact): `testflight`.
3. Recommended protection rules:
   - **Required reviewers**: Jared
   - **Deployment branches**: selected branches / patterns you trust (e.g. `cursor/**` or a release tag pattern)
4. Under **Environment secrets**, add:

| Secret name | Value |
|---|---|
| `ASC_KEY_ID` | Key ID from step 4 |
| `ASC_ISSUER_ID` | Issuer ID from step 4 |
| `ASC_KEY_P8` | Full contents of the `.p8` file (including `-----BEGIN PRIVATE KEY-----` lines) |

5. Under **Environment variables** (not secrets), add:

| Variable name | Value |
|---|---|
| `APPLE_TEAM_ID` | Your 10-character Team ID |

6. Confirm no signing secrets exist as repository-wide secrets for this flow.

---

## 6. Confirm project metadata (already in repo)

| Setting | Expected |
|---|---|
| Bundle ID | `com.jarededwards.drivemind` |
| Display name | `DriveMind` (`INFOPLIST_KEY_CFBundleDisplayName`) |
| Marketing version | `0.1.0` |
| Build (`CURRENT_PROJECT_VERSION`) | `1` locally; CI upload overrides with `github.run_number` |
| Deployment target | iOS 26.0 |
| App icon | `AppIcon.appiconset` 1024×1024 |
| Export compliance | `ITSAppUsesNonExemptEncryption = false` |
| Launch screen | `UILaunchScreen` generation enabled |

---

## 7. Dispatch the TestFlight workflow

1. Merge is **not** required for a branch workflow_dispatch if the workflow file exists on the default branch **or** you run it from the Actions UI on a branch that contains `.github/workflows/ios-testflight.yml`. Prefer running from the reviewed PR branch SHA.
2. Actions → **DriveMind TestFlight (signed upload)** → **Run workflow**.
3. Inputs:

| Input | Value |
|---|---|
| `confirm_sha` | Full 40-character commit SHA you approved |

4. Approve the `testflight` environment gate when prompted.
5. Wait for the job to archive + upload. Then in App Store Connect → TestFlight → wait for **Processing**.
6. Add yourself as an internal tester; install via the TestFlight app.

---

## 8. First-device smoke (after install)

1. Plug in the USB-C SSD; confirm it appears in Files.
2. Open DriveMind → **Choose USB-C drive folder** → pick the approved root.
3. Tap **Build / re-index local FTS5**; confirm progress + cancel work.
4. Unplug → relaunch → confirm bookmark preserved → **Reconnect saved folder** after replug.
5. Chat tab: if Apple Intelligence is available, ask a question that should call `search_text` / `list_folders`.
6. Add an excerpt to the Bundle tab → **Export / Share Distilled Bundle**.
7. Optional: run Shortcuts using **Search Drive** / **Build Distilled Bundle**.

---

## 9. Safety checklist

- [ ] No `.p8` / passwords in git, chat, or CI logs
- [ ] Secrets only under Environment `testflight`
- [ ] Workflow is `workflow_dispatch` only (not `pull_request`)
- [ ] Actions pinned by commit SHA
- [ ] `persist-credentials: false` on checkout
- [ ] Key removed from runner temp in an `if: always()` step
- [ ] Plan to revoke `DriveMind-CI` key after the proof window

---

## 10. Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| `authentication` / signing errors | Wrong Key ID / Issuer / `.p8` / Team ID | Re-check Environment secrets/vars; confirm Admin key |
| Bundle identifier unavailable | App ID or ASC app record missing | Complete §2–§3 |
| Xcode version mismatch | Runner not on Xcode 26 | Confirm job runs on `macos-26`; inspect `xcodebuild -version` |
| Processing stuck in ASC | Normal delay / missing compliance | Wait; `ITSAppUsesNonExemptEncryption` should skip the prompt |
| Chat unavailable | Device/OS without Apple Intelligence, or AI disabled | Use Drive + Shortcuts tools; enable Apple Intelligence if eligible |
