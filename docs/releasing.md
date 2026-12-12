# Releasing Tweaks

Tweaks is distributed directly as a signed and notarized Apple Silicon ZIP
attached to a GitHub Release, with a Sparkle `appcast.xml` beside it. The app's
feed is `https://github.com/erikrole/tweaks/releases/latest/download/appcast.xml`
(`SPARKLE_FEED_URL` in `project.yml`), so every release must attach its own
`appcast.xml`. Homebrew is intentionally deferred until the app has a stable
release cadence.

There is no release workflow in this repository; releases are built locally with
`scripts/release-macos.sh` and published to GitHub by hand.

## Prerequisites

- Apple Developer Program membership.
- A **Developer ID Application** certificate and private key in the local
  keychain. The script picks the first one it finds unless `DEVELOPER_IDENTITY`
  names one.
- For notarization, one of: an `asc` profile (`ASC_PROFILE`), a `notarytool`
  keychain profile (`NOTARY_PROFILE`), or an App Store Connect API key
  (`NOTARY_KEY_ID`, `NOTARY_ISSUER_ID`, `NOTARY_PRIVATE_KEY_PATH`).
- The Sparkle EdDSA private key in the login Keychain. Its public half must match
  `SPARKLE_PUBLIC_ED_KEY` in `project.yml`, which the build writes to
  `SUPublicEDKey`.
- Xcode, XcodeGen and `python3`. The script fetches Sparkle's `generate_keys` and
  `sign_update` tools itself by resolving packages into `build/release-packages/`.

## Modes

The script reads the version and build number from `project.yml`, refuses to run
with uncommitted changes, and archives an exact `git archive` snapshot of `HEAD`,
embedding that commit as `TweaksSourceRevision`.

```sh
# Signed local candidate: archive, export, verify. No notarization, no appcast.
TEAM_ID="YOUR_TEAM_ID" ./scripts/release-macos.sh            # same as --stage

# Release: also notarize, staple, Gatekeeper-check, Sparkle-sign and write appcast.xml.
TEAM_ID="YOUR_TEAM_ID" \
NOTARY_PROFILE="offload-notary" \
RELEASE_NOTES_FILE="/path/to/notes.md" \
./scripts/release-macos.sh --notarize

# Check that a built app's SUPublicEDKey matches the Keychain's Sparkle key.
./scripts/release-macos.sh --preflight /path/to/Tweaks.app
```

The existing local `offload-notary` profile is shared by this team's macOS apps.
The former example profile name `Tweaks-notary` is not configured on this Mac.
`RELEASE_NOTES_FILE` must be a nonempty Markdown file; it becomes the appcast
item's description.

Each run writes to a new, empty folder (set `OUTPUT_DIR` to choose another; an
existing nonempty folder is refused):

```text
.release/<version>-<short commit>/            # --stage
.release/<version>-<short commit>-notarized/  # --notarize
  Tweaks-<version>-arm64.zip
  Tweaks-<version>-arm64.zip.sha256
  release-manifest.json
  appcast.xml            # --notarize only
  release-notes.md       # --notarize only
```

The script checks the exported app for deep/strict code signing, Developer ID
authority, team, Hardened Runtime, a secure timestamp and arm64 only. It then
extracts the ZIP and checks its signature, checksum, bundle IDs, the version and
build of the app and its Finder Sync extension, the embedded `TweaksMedia.bundle`,
the macOS 27.0 minimum, and the source revision. With
`--notarize` it also requires an accepted notarization, staples and validates the
ticket, runs Gatekeeper (`spctl`), checks the Sparkle key again, and signs and
verifies the ZIP with `sign_update`.

## Publishing

The script stops at local artifacts ("GitHub publication is a separate step").
After a `--notarize` run:

1. Tag the release commit `v<version>` and push the tag.
2. Create the GitHub Release for that tag with user-facing notes, attaching the
   ZIP, its `.sha256` and `appcast.xml`.
3. Mark it as the latest release so the feed URL serves its `appcast.xml`.

Do not commit certificates, private keys, provisioning assets, notarization
credentials or the Sparkle private key. `.release/` and `build/` are ignored.

## Release records

### Verified updater release: 0.1.8 (build 11)

Published October 23, 2026 at [Tweaks 0.1.8](https://github.com/erikrole/Tweaks/releases/tag/v0.1.8). Source commit: `21062a918cbd33cdc8ce52151ce8f34bb2f47fbb`. The app and its owned extensions/helpers require macOS 27.0 in Info.plist and Mach-O. The arm64 ZIP is Developer ID signed with Team `T26T3G8C7Q`, accepted by Apple notarization, stapled, and accepted by Gatekeeper after fresh extraction. ZIP/checksum/provenance digests match GitHub. Host tests: 190 reported, 2 skipped, zero failures. AppUpdater’s live download/verification path also passed for this public release.

### Verified updater release: 0.1.11 (build 15)

Published November 7, 2026 as [latest stable](https://github.com/erikrole/Tweaks/releases/tag/v0.1.11),
from clean source `105d1c94bda92e016da80327364d90a58f69de13`. Assets are
`Tweaks-0.1.11-arm64.zip` and its `.sha256`. ZIP SHA-256:
`8fa69ba544ad3096ea47c0b8102ed81f6e50f34406a88c59884b4e1bbb9a9414`.

Apple notarization accepted submission `c39220a3-e472-45ff-802e-f2684ae57653`.
Fresh extraction passed deep/strict signing, stapling and Gatekeeper
(`Notarized Developer ID`). The embedded bundle is 0.1.11 build 15, arm64,
macOS 27+, with the source revision above.

The exact updater pin `be0d006ed0899cc4e661791c41dbc5c23999f261` prefers the
versioned native-architecture ZIP before the configured `Tweaks.zip` fallback;
a stable-name alias is not required. A temporary helper compiled from that pin
fetched the live latest release, verified it is newer than 0.1.10, downloaded it,
and completed `UpdateInstaller.prepare` with the expected team, bundle ID,
version and Gatekeeper checks. Its downloaded SHA matched the published ZIP.
The destination was a new private temporary folder; no running app, user
preferences, swap or relaunch was involved.

### Release: 0.1.12 (build 16)

Published November 29, 2026 as [latest stable](https://github.com/erikrole/Tweaks/releases/tag/v0.1.12),
built locally with `release-macos.sh` (its pre-Sparkle form) from clean source
`f936418b126a845fc5f8cea7de7817af439b2842`.

- **Assets:** `Tweaks-0.1.12-arm64.zip` and its `.sha256`.
- **ZIP SHA-256:** `df730c4721a86b2a51553aa3cc48adec1af42f1613dc34498a8abfa43ae997ab`. It matched after downloading from GitHub.
- **Notarization:** Apple accepted submission `8c7fd49e-7445-4841-9639-fb25eb671936`.
- **Fresh extraction:** passed deep/strict signing, stapler validation and Gatekeeper (`Notarized Developer ID`, Team `T26T3G8C7Q`). The bundle is 0.1.12 build 16, arm64, macOS 27+, with the source revision above.
- **Tests on the release sources:** Debug and Release suites passed 226 tests (3 opt-in skips), and the package passed 20 tests.
- **Not run:** a live AppUpdater download and prepare from 0.1.11, and local installation.


### Release: 0.1.15 (build 19)

Tagged `v0.1.15` on `a6a4ed91187f995daf546c98b569f56d50895bb5` and published December 12, 2026.

- **Assets:** `Tweaks-0.1.15-arm64.zip`, its `.sha256`, `appcast.xml` and `release-manifest.json`.
- **ZIP SHA-256:** `d59a11b06d5e57fe26ac90662fb76a6a6a08331e22d573108305986ec7fe7d08`. It matched after downloading from GitHub, and the live `latest/download/appcast.xml` reports 0.1.15 build 19.
- **Notarization:** Apple accepted submission `a0f1bc4b-59cb-424d-9342-63342b95c75e`.
- **Fresh extraction:** passed deep/strict signing, stapler validation and Gatekeeper (`Notarized Developer ID`, Team `T26T3G8C7Q`). The app and the Finder Sync extension are 0.1.15 build 19 with the source revision above.
- **Tests on the release sources:** Debug and Release suites passed 250 tests (3 opt-in skips), the package passed 21 tests, and the benchmarks exited 0.
- **Local install:** 0.1.14 was quit normally and the exact notarized app was installed to Applications before publishing. It launched as 0.1.15 (19), the saved Keep Awake session resumed, Finder Sync registered at 0.1.15, and the first seconds logged no faults or layout warnings. Three error-level lines came from system frameworks (CoreAudio `AddInstanceForFactory`, Sparkle's gentle-reminder warning, one TCP reset).
- **Not run:** a live Sparkle update from 0.1.14, a direct Accessibility trust check (the designated requirement is identical to the installed 0.1.14), a real disk-image install, and live share, Finder, NAS and sleep behaviour.

### Release: 0.1.14 (build 18)

Tagged `v0.1.14` on `e32e79fdb002d4322c24bd6a4cf253a72f4b246c` and published December 11, 2026.

- **Assets:** `Tweaks-0.1.14-arm64.zip`, its `.sha256`, `appcast.xml` and `release-manifest.json`.
- **ZIP SHA-256:** `3b303113621f0baedb2a299333b55b3ff02b9573340068f0ab4461915566e138`. It matched after downloading from GitHub, and the live `latest/download/appcast.xml` reports 0.1.14 build 18.
- **Notarization:** Apple accepted submission `9db64846-4332-4cf5-a72f-025ff00f8e3e`.
- **Fresh extraction:** passed deep/strict signing, stapler validation and Gatekeeper (`Notarized Developer ID`, Team `T26T3G8C7Q`). The app and the Finder Sync extension are 0.1.14 build 18 with the source revision above.
- **Tests on the release commit:** Debug and Release suites passed 239 tests (3 opt-in skips), and the package passed 21 tests. Benchmarks last ran on the parent commit `294d91b`.
- **Local install:** 0.1.13 was quit normally and the exact notarized app was installed to Applications before publishing. It launched as 0.1.14 (18), the saved Keep Awake session resumed, Finder Sync registered at 0.1.14, and the first minutes logged no faults and no layout warnings. Two error-level lines came from system frameworks: a CoreAudio `AddInstanceForFactory` message and Sparkle's warning that a background app does not implement gentle update reminders.
- **Not run:** a live Sparkle update from 0.1.13, a direct Accessibility trust check (the designated requirement is identical to the installed 0.1.13), and live Finder, NAS and sleep behaviour.

### Release: 0.1.13 (build 17)

Tagged `v0.1.13` on `c128ad4` and published December 11, 2026 as the first Sparkle
release. The installed classic 0.1.12 updated and relaunched from Applications,
and Finder Sync stayed enabled on 0.1.13. An isolated logout-reason quit left the
previous build installed, and an approved ordinary quit installed the exact
notarized candidate. Asset digests, notarization IDs and test results for this
release were not recorded here.
