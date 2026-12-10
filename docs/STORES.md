# Store release runbook

Nothing here runs until a `v*` tag is pushed. No tag, no GitHub Release, no
submission exists today. This file is the full checklist for going live.

## What the pipeline does

| Event | Workflow | Result |
|---|---|---|
| Push a tag `vX.Y.Z` | `release.yml` | Builds Linux (tar.gz, AppImage, .deb, .rpm), Windows (zip, NSIS setup exe), macOS (arm64 + x86_64 .app zip and .dmg; Developer ID signed, notarized and stapled when the six Apple secrets exist). Writes `SHA256SUMS`, fills every store manifest from those sums into `store-manifests-X.Y.Z.tar.gz`, and creates a **draft** release. A tag with a `-` (for example `v0.2.0-rc1`) makes a draft pre-release |
| Actions → Release → Run workflow (no tag) | `release.yml` | Dry run: builds and signs, uploads a 3-day `dry-run-dist` artifact, creates **no** tag and **no** release |
| You click **Publish** on the draft | `distribute.yml` | Pushes the cask and formula to your Homebrew tap, the manifest to your Scoop bucket, and opens the winget-pkgs PR. Each job skips itself when its secret or variable is missing. Pre-releases are skipped |
| Actions → iOS TestFlight → Run workflow | `ios-testflight.yml` | iOS 26 SDK archive, then a TestFlight upload if the four App Store Connect secrets exist. PRs touching `ios/` run only the unsigned archive |

The version comes from the tag (`-Dversion=`); `build.zig`'s default is only for local builds.

## Secrets and variables (Settings → Secrets and variables → Actions)

| Name | Kind | Needed for |
|---|---|---|
| `CSC_LINK`, `CSC_KEY_PASSWORD`, `CODESIGN_IDENTITY`, `APPLE_ID`, `APPLE_APP_PASSWORD`, `APPLE_TEAM_ID` | secrets | Signed, notarized Mac DMG ([SIGNING.md](../packaging/SIGNING.md)). Team ID `4NJ8T765L2`. Without them the Mac files ship unsigned, so Gatekeeper warns and Homebrew users see a quarantine prompt |
| `HOMEBREW_TAP_TOKEN` (secret) + `HOMEBREW_TAP_REPO` (variable, e.g. `AndrewGrayYouNeeK/homebrew-tap`) | | Auto-updating the tap. Fine-grained PAT, contents:write on that repo only |
| `SCOOP_BUCKET_REPO` (variable, e.g. `AndrewGrayYouNeeK/scoop-bucket`) | | Scoop bucket; reuses `HOMEBREW_TAP_TOKEN` (give it both repos) |
| `WINGET_TOKEN` | secret | Classic PAT with `public_repo`, plus a fork of `microsoft/winget-pkgs` under your account. Works only after version 1 was merged by hand |
| `APP_STORE_CONNECT_API_KEY_ID`, `APP_STORE_CONNECT_ISSUER_ID`, `APP_STORE_CONNECT_API_KEY_P8`, `APPLE_TEAM_ID` | secrets | TestFlight upload. The key needs the App Manager role. `APPLE_TEAM_ID` is shared with the Mac list |

## Which store goes live with which step

| Store | Goes live when | Manual part |
|---|---|---|
| GitHub Release (DMG, Windows zip + setup exe, AppImage, deb, rpm, tarballs) | You click Publish on the draft | none |
| Homebrew cask + Linuxbrew formula | Publish, once the tap repo + token + variable exist | Create the tap repo once (`brew install --cask AndrewGrayYouNeeK/tap/deathterminal`) |
| Scoop | Publish, once the bucket repo + variable exist | Create the bucket repo once (`scoop bucket add youneek https://github.com/AndrewGrayYouNeeK/scoop-bucket`) |
| winget | A PR to `microsoft/winget-pkgs` is merged by Microsoft (days) | Submit version 1 yourself from the manifests in `store-manifests-*.tar.gz`; later versions are automatic with `WINGET_TOKEN` |
| Flatpak / Flathub | Flathub review passes | PR to `flathub/flathub` using `packaging/flatpak/`. Known risks: Flathub prefers source builds over a repacked binary, and the app id `org.youneek.*` needs a domain you control that serves a trusted certificate |
| AppImage, .deb, .rpm | Publish | none (unsigned) |
| TestFlight (iPhone) | Manual run of iOS TestFlight after the checklist below | App Store Connect record, see below |

## Mac app: not the Mac App Store

Direct download only (Developer ID + notarization). The Mac App Store needs the
sandbox, and a terminal needs an unsandboxed shell.

## iPhone app: what is missing for TestFlight

Bundle ID: `com.github.andrewgrayyouneek.deathterminal.ios`. Team `4NJ8T765L2`. CI archives with Xcode 26 / iOS 26 SDK (needed for new uploads).

Done in the repo: XcodeGen project, 1024 px skull icon (no alpha), privacy manifest
(`PrivacyInfo.xcprivacy`: no tracking, no collected data, no required-reason APIs
used), fastlane lane, the workflow above, the unsigned iOS 26 archive check.

Andrew must do:

1. **App Store Connect API key** (Users and Access → Integrations → App Store Connect API, role App Manager). Download the .p8 once and add the four secrets above.
2. **Register the bundle ID** in the developer portal (or let the first signed build do it) and **create the app record** in App Store Connect (name "Death Terminal", the bundle ID, primary language, SKU). The lane's `latest_testflight_build_number` fails until the record exists.
3. **Privacy policy URL** (required). A draft is in [privacy-policy-draft.md](privacy-policy-draft.md); it has to be hosted at a public URL, and updated if the sign-in PR (#94) merges because that collects an email address.
4. **Export compliance.** The app uses SSH encryption through Citadel. Decide the answer in App Store Connect (non-exempt encryption: annual BIS self-classification report applies). Until `ITSAppUsesNonExemptEncryption` is set in the plist, App Store Connect asks on every build. It is not set in the repo on purpose.
5. **Store listing**: description, keywords, support URL, 6.9" iPhone screenshots (and iPad if iPad stays in `TARGETED_DEVICE_FAMILY`), age rating questionnaire, App Privacy answers (match the manifest).
6. **If the required sign-in (#94) ships**: Apple review needs a working demo account in the review notes, and apps with account creation must offer in-app account deletion (guideline 5.1.1(v)).
7. Internal TestFlight needs no review. External testers and App Store release need Apple review.

## Order to go live

1. Add the six Apple secrets. Run **Release** manually once (dry run) and check that notarization passes.
2. Create the tap (and bucket) repo, add `HOMEBREW_TAP_TOKEN` and the variables.
3. Say go: push `v0.1.0` (or the version you choose). Review the draft release, run `spctl -a -vv` on the DMG.
4. Click Publish. Tap and bucket update; submit winget and Flathub by hand.
5. iPhone: secrets, app record, privacy URL, then run **iOS TestFlight**.
