# Tweaks

Tweaks is a small background app for macOS that does a handful of quality-of-life
things, chosen from the Supercharge features actually in use on one Mac. It has no permanent
menu bar icon; open it again from Finder, Spotlight or Raycast to see its settings,
where every tweak has its own control.

Settings uses a native macOS sidebar with a keyword filter and General, Audio, Files &
Finder, Copied Links, Keep Awake, Windows, Network, Shortcuts and Activity pages.
Standard controls and grouped sections follow system light/dark appearance and accent
colors. The window is resizable. ⌘, opens Settings, ⌘W closes it while Tweaks keeps
running, and the explicit Quit command (⌘Q) quits through the normal recovery checks.

**General**
- **Menu bar** groups eight independent controls. The mute icon still defaults to
  on. Click it to unmute. The other seven are opt-in.
  - Keep the battery icon and show its percentage on battery power only. Show
    Wi-Fi for the active connection and Displays for an external screen.
    Turning a rule off or quitting restores the previous Control Center value.
  - Time Machine uses a separate clickable indicator for active backups and
    detected failures. Keep the permanent system item in Bartender's hidden
    row. Tweaks checks local session status about every 45 seconds while idle,
    every 15 seconds while running, and checks for explicit backupd outcomes
    after a backup and every five minutes. Missing log records can delay or
    prevent detection. No backups are started or stopped.
  - Compatible Refresh and Cutdown builds show pending updates and decisions.
    Reopen the app to access it when hidden. Monitor expands to CPU and GPU
    after 15 seconds at 75% or above, then shrinks after 30 seconds below 50%.
    Allow these apps and Tweaks through any menu bar manager. Each companion
    reads its own switch at launch and when the settings change.
- **Launch at login** registers Tweaks as a login item. On first use it follows
  whatever macOS already has registered. If macOS needs your approval, Settings says
  so and offers **Open Login Items…**.
- Updates and **Quit Tweaks** are here too; see [App updates](#app-updates).

**Send to Overcast**
- Right-click downloaded MP3 or M4A audio in Finder and choose **Send to Overcast…**.
  Review the selected files, sign in to Overcast in Tweaks once, then click
  **Upload to Overcast**. The same action is in **Files & Finder**; choosing files
  there that can't be uploaded shows a message saying why.
- Up to 20 files are uploaded one at a time through Overcast's website. Tweaks
  confirms each new item in the Uploads list. Originals stay in place. Overcast's
  account/storage requirements still apply; each file must be downloaded and no
  larger than 1 GB. Open Uploads in the iOS app to listen after synchronization.
- If interrupted, review Overcast's list and select only missing files again.
  **Stop Upload** stops further work; an item already accepted by the server may
  remain. Sign-in uses a separate persistent web session inside Tweaks.
- [Implementation and verification](docs/overcast-2026-11-07.md) distinguish local
  fixture tests from the live account and iPhone checks still needed.

**Keyboard and sound**
- Caps Lock with no delay: a normal tap toggles it instantly (the HID
  `CapsLockDelayOverride` property, reapplied on wake and every fifteen minutes). Turning it
  off restores each keyboard's previous delay from this boot, or macOS's usual
  quarter-second hold if Tweaks never saw another value.
- One **Volume limits** section combines the default wake maximum (40% until you
  change it) and optional per-device limits. When both apply, the lower maximum
  wins. After waking, an output whose volume is controlled only by its own hardware
  is left alone and reported as such, not as a failure.
- Per-device limits apply when you switch outputs or raise the volume, with an
  option to mute the next output when switching away from a selected device. Limits
  never raise the volume, including quieter individual channels; master and
  channel-only software controls are supported. Devices with their own hardware
  control are identified in settings and left alone.
- The play/pause key no longer opens Music; opening Music yourself still works.

**Downloads**
- File extensions lowercased as downloads land (`IMG_0001.JPG` → `IMG_0001.jpg`).
- Calendar invites (`.ics`) open in Fantastical with their alarms removed, then go to
  the Trash.
- When a disk image you downloaded mounts with a single app inside, Tweaks offers to
  copy it to Applications (the old copy goes to the Trash), eject the image, trash the
  `.dmg` and open the app. An app that fails the Gatekeeper check, is older than the
  installed copy, comes from a different developer, is a different app with the same
  name, or has no readable developer or version when the installed copy has one, is
  not installed. If Applications changes after you approve, nothing is replaced. If the old
  app cannot go to Trash, its recovery path is shown. If eject fails, the downloaded
  image is kept.
- Optional duplicate-download review compares new files with existing files in
  Downloads. Exact matches stay intact, with **Show Both**, **Keep Both**, and
  **Trash New Copy** actions. The trash action checks both files again. Duplicate
  ZIPs and invites are not automatically extracted/imported. Empty files, links,
  hard links, and files with resource forks are excluded; review entries last for
  the current app session.

**Screenshots**
- Optional **Copy new screenshots** (Files & Finder) copies each screenshot as it is
  saved, so the file and the clipboard are both ready. It follows the save location
  chosen in the ⇧⌘5 options and works with the normal macOS shortcuts.
- A thumbnail stays at the bottom right for a minute. Drag it into another app, or
  click it to open the file in Preview. A full-screen capture of several displays
  saves every display and copies the main one.
- macOS doesn't save the file until its own floating thumbnail closes, so that
  thumbnail is turned off while this runs, for screen recordings too. It comes back
  when you turn this off or quit Tweaks.

**More downloads and clipboard**
- New `.zip` downloads are extracted next to the archive (one item comes out as is,
  several go in a folder named after the zip), then the zip goes to the Trash.
- Tracking parameters (`utm_…`, `fbclid`, YouTube and Spotify `si=`, X `s=`/`t=`, …)
  are stripped from copied links within a few seconds; a fast paste can happen
  before cleaning. Only a clipboard holding a single http(s)
  link is touched, and password-manager items never are. The parameters that stay
  are kept exactly as copied (a `%2B` stays `%2B`). If macOS won't take the cleaned
  link, the original copy is put back rather than leaving the clipboard empty.
- **Clean Link Now** runs immediately, including when automatic cleaning is off or
  paused. **Restore Original** restores all original clipboard formats only while
  Tweaks still owns that clipboard generation. Site exclusions cover the named
  domain and its subdomains. An optional global shortcut starts unassigned.

**Automatic actions and history**
- Feature controls show Ready, Working, Active, Waiting, Paused, Blocked or Off.
  Activity highlights active and attention-needed features, with Show all features
  for a complete overview. Manual Keep Awake and render holds are shown separately.
- In **Activity**, pause Downloads processing, disk-image offers and automatic link
  cleaning for 15/30/60 minutes or until a chosen date/time, change a pause, or resume
  early. An optional unassigned shortcut toggles a 30-minute pause. Saved feature switches do not change;
  the deadline survives relaunch and expires after sleep, and a deadline that has
  already passed is cleared at launch. A pause ending on another day shows its date
  as well as the time. Files received while
  paused remain untouched on resume. Already-started file transactions finish;
  pending disk-image offers are canceled. Manual actions remain available.
- **Activity → Recent actions** shows the latest 100 actions from the current
  session: downloads, installer, duplicate review, image export, Overcast, link,
  volume, network, Keep Awake and pause. Clear it at any time. History and original
  clipboard contents stay in memory only.

**Sleep**
- Tweaks tries to eject idle external drives as the Mac sleeps, using the same
  checks as **Eject Idle External Drives**. Drives in use, and every drive while a
  render engine is running, stay connected. If the drives can't be inspected,
  nothing is ejected. After waking you are told which drives stayed connected and
  why; there is no notice when no eligible drive was mounted.
- **Eject Idle External Drives** is also available on demand, with an optional
  configurable shortcut. It checks mounted sibling volumes on each physical drive,
  lists the processes keeping a drive busy, and uses normal eject without force.
  Running render engines, unknown drive mappings, and unreadable open-file checks
  stop eject work.
- The Mac stays awake (the display can still sleep) while After Effects, aerender,
  Media Encoder or Premiere is busy (half a core or more) or a render engine such
  as aerender is running, until two minutes after the work stops.

**Network**
- Optional **Move GlobalProtect to Ethernet** detects usable wired Ethernet on any
  wired interface, built in or on a USB or Thunderbolt dock (including Satechi and
  CalDigit TS5 Plus). If GlobalProtect stays on Wi-Fi, it briefly reconnects Wi-Fi
  to move the tunnel, then restores Wi-Fi. It verifies the wired router and VPN
  gateway first, leaves user-disabled Wi-Fi alone, and makes one attempt per
  connection with a five-minute cooldown.
  It never changes VPN authentication; Duo may still be required by the VPN.
  Turning the feature off or quitting restores any Wi-Fi state it owns.
- **Remind me to reconnect GlobalProtect** (off unless you turn it on): if you leave the wired
  network with GlobalProtect turned off, one notification reminds you to reconnect
  it. Tweaks never connects, disconnects or reroutes the VPN.
- Network shares are unmounted as the Mac sleeps and remounted after wake once the
  server answers. A share with an open file, and every share while a render engine
  is running, stays connected. Unresolved restores persist across further sleeps
  and app restarts; network changes trigger retries, with a one-minute retry after
  the initial attempts.
- **Keep work shares connected** retries after dock, VPN route/DNS and wake changes.
  A share counts as connected when it is mounted from the same server under any of
  its usual names (short, full, `.local`, or a numeric address); a share of the same
  name on another server does not count. Addresses must not contain a password.
  While the VPN settles, short retries only re-check whether the server is
  reachable; after a failed or timed-out mount, that share isn't tried again for
  five minutes. Mount requests
  time out after 25 seconds and cancel without waiting forever for the system helper.
  A verified macOS SMB account-lookup hang can reset that user's share helper only
  when no network shares are mounted and no sleep/unmount work is running; resets
  have a ten-minute cooldown. Active shares are left connected. Saved keychain
  credentials are used; VPN/Duo authentication still needs the user when requested.
  Empty macOS mount reservations can be reused to preserve the usual /Volumes path;
  files and mount folders are never deleted or renamed. The server list and enable
  switch remain separate, and turning the switch off cancels pending work.

**Keep Awake** (replaces caffeinate)
- Two modes, both running until you stop them:
  - **Away** (A): while you're logged in and unlocked, the Mac stays awake and
    idle never locks it, so you and remote agents can get in. The display never sleeps;
    instead the built-in screen fades to 0 (external displays fade to black) after
    two idle minutes and comes back on any key or mouse input. It doesn't dim on its own while
    another process holds the display on, such as a video playing in Safari, Chrome,
    QuickTime or IINA; Tweaks' own hold and a `caffeinate -d` hold don't count.
    **Dim now** (Z) starts Away already dimmed; with a session running it keeps that
    session's end unless you pick a new one in the panel, and it dims even while a
    video holds the display on. A lock you start
    yourself is kept: at the lock screen Away only holds the Mac awake and stops dimming
    until you unlock. macOS manages keyboard backlighting. With the screen saver set to Never,
    Away leaves the macOS keyboard inactivity timer free to run.
  - **Screen stays on** (O): no dimming, no sleep, for renders or anything you
    want to watch.
- Tap Hyper+/ (⌃⌥⇧⌘/) for Screen stays on; hold it for Away. A tap stops the
  running session, except in the last five minutes of a timed session, where it
  adds an hour. Holding during Screen stays on switches to Away and keeps the
  session's end (a time or an app), as Dim now does; holding during Away stops it.
  The menu bar shows a sun or a moon for the running mode; click it for the
  panel: two mode cards, ⌥-click Away (or Z) to dim now, Stop (S). Arrow keys move
  between the two cards, Return starts the selected one, Esc closes. Shortcuts are
  changeable in the Tweaks window.
- The **Keep Awake shortcuts** switch controls the shortcuts only. Links, the panel
  and **Start Session** in Settings work with it off, and turning it off leaves a
  running session alone; stop it from the panel, Settings or `tweaks://awake/stop`.
- Renders keep the Mac awake on their own with the "Awake while rendering" tweak.
- A pill appears when a session starts or stops. The ending-soon pill names your
  Keep Awake shortcut, and leaves the hint out when none is assigned or Keep Awake
  shortcuts is off. Any session stops at 15% battery when unplugged.
- Settings and the menu-bar panel offer 30 minutes, 1/2/4 hours, a chosen date/time,
  or a chosen running app in addition to Until I stop it. These are session choices;
  they do not change your existing shortcut behavior or saved defaults. Invalid
  deadlines and apps that have exited leave the running session unchanged.
- Links for scripts: `tweaks://awake/away`, `/screenon`, `/screenoff` or `/dark`
  (Dim now), `/stop`, `/toggle`, `/menu`; a trailing slash is fine. Timed and job
  links keep the Mac awake but let the display sleep unless `&display=1` is added;
  `&power=1` pauses them on battery. The older timed links
  (`?minutes=`, `?hours=`, `?until=`, `?app=<bundle identifier>`,
  `?done=render|downloads|upload|copy`) still work, and a bare `tweaks://awake`
  starts the 12-hour default. A link with an unknown path, or a time, job or app
  Tweaks can't use, is ignored with a message and leaves the running session alone.

**Finder** (formerly Finder Utilities)
- Copy Path with NAS, Box and Google Drive roots shortened (any mounted volume is shortened; a volume or share root is copied in full)
  (`/Volumes/users/shares/Media/Foo.mov` → `Media/Foo.mov`), Copy Original Path, and
  Inspect Media (frame size, frame rate, duration, codec, alpha, color, audio, DPI).
  Turn it on in System Settings › Login Items & Extensions › Finder Extensions. The
  path logic lives in `Packages/FinderUtilitiesKit`; see
  `docs/finder-utilities-plan.md`. AVFoundation and ImageIO live in
  `TweaksMedia.bundle` and are loaded the first time Inspect Media reads a real
  file, so Finder Sync does not keep them mapped while it is idle.
- Finder menus open without waiting for metadata. A first lookup may show
  “Loading…”; reopen the menu to see the cached result. A failed or timed-out read
  is tried again the next time the menu opens, and a result older than 30 seconds
  is read again while the previous one stays visible.
- Video alpha comes from what the track declares, not from the codec name, so HEVC
  with alpha is reported. A ProRes 4444 file written without alpha has not been
  checked against a real After Effects render.
- **Quick Image Actions…** opens selected images in Tweaks for JPEG, PNG, or HEIC
  export, original-size or 1024/2048/4096-pixel longest-edge resizing, and optional
  metadata removal (including location). Up to 20 images per selection; choosing
  more shows a message. Originals
  remain intact and exports use unique names beside them. JPEG transparency is
  composited on white. Animated/multi-page input is rejected. The same panel is
  available in Tweaks settings without the Finder extension.

**Windows and notifications** (need Accessibility permission)
- Hyper+N (⌃⌥⇧⌘N) closes every notification on screen.
- "Shortcut is running" banners from Shortcuts close themselves.
- The green window button fills the screen without macOS full screen; click it again
  to restore the window. Hold ⌥ for normal full screen. A greyed-out green button
  (fixed-size windows) and a plain click on a full-screen window are left to macOS.
- Apps you pick (Preview and TextEdit to start) quit when their last window closes.
- Optional saved window layouts for each monitor arrangement. Enable **Restore
  saved window layouts**, arrange your windows, and choose **Save This Layout**.
  Tweaks restores matching open windows when that exact display setup returns;
  manual save/restore shortcuts are configurable. Closed, full-screen, minimized,
  or ambiguous windows are left alone. Window identity is stored as a fingerprint.

**Shortcuts**
- Keep Awake (Hyper+/) and Clear all notifications (Hyper+N) come assigned. The
  Keep Awake panel, Dim now, save/restore layout, eject, clean link and pause
  shortcuts start unassigned. Assigning keys that another action uses moves them.
- A shortcut does nothing while its feature's switch is off. Clean Link Now and the
  pause toggle are the exceptions; they always work.

The new automatic window-layout, device-volume, duplicate-review, and Ethernet
VPN handoff features are off by default. The new save/restore/eject shortcuts start unassigned; choose their
keys in **Shortcuts** and enable the corresponding feature. Image export and the
manual eject button run only when selected.

Nothing runs as root. Tweaks has no helper of its own; updates use the Sparkle
installer components inside the app bundle. Downloads watching starts after an
asynchronous snapshot of existing files; only later arrivals are processed. File
checks, renames, invite preparation, ZIP validation/extraction, and DMG file work
run in the background so they do not block settings or shortcuts. ZIPs extract one
at a time, and files changed while queued must settle again before extraction.

The settings window, Keep Awake panel and HUD are AppKit. Tweaks' own code does not
use SwiftUI, but the updater package links it, so the app loads it at launch.
Finder Sync is loaded in the app only while
the settings window is open. Polls that used to run all the time (Accessibility,
copied links, Shortcut banners, quit-on-last-window, render CPU) now wait longer,
or don't run until the thing they watch is actually happening. Turning a tweak off
stops its timer or observer; Caps Lock and the green button also put back the delay
or the window frames they changed. Turning Keep Awake shortcuts off removes the
shortcuts and leaves a running session alone. Network
shares unmounted for sleep are still remounted if that switch is turned off before
they come back.

## Build and run

Requirements: macOS 27 or later, Xcode 27 or later, and XcodeGen.

```sh
xcodegen generate
xcodebuild -project Tweaks.xcodeproj -scheme Tweaks -configuration Debug CODE_SIGNING_ALLOWED=NO build
```

The local **Run** action uses `./script/build_and_run.sh --verify`: build a
Developer ID-signed Release, preserve the installed copy under
`~/Code Support/Tweaks/local-builds/`, install and launch. Quit Tweaks normally
first so it can release any manual Keep Awake session and restore owned state.
The script checks the existing signing requirement before installation. Use
`--build-only` to build without restarting or replacing the installed app.
After a clean committed build, `--install-built` installs that verified result
without rebuilding; its embedded source revision must match the current commit.

Releases are built with `scripts/release-macos.sh`; see [releasing](docs/releasing.md).

## Test

```sh
xcodebuild -project Tweaks.xcodeproj -scheme Tweaks -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO test
(cd Packages/FinderUtilitiesKit && swift test)
```

The app test host skips normal background-tweak startup. Download tests use
temporary fixtures. The live-share check skips when no network share is mounted.

## Dock diagnostics

The [CalDigit incident investigation](docs/dock-hang-2026-10-22.md) records the
closed-lid Dell built-in-DP / LG USB-C-to-DP layout, display timeouts continuing
after Tweaks exited, and a later Bluetooth watchdog failure. The full freeze's
cause remains unresolved. The recurring history predates the TS5, occurs with
GlobalProtect connected/reconnecting, and includes iOS attachment triggers.
Older directory-service thread exhaustion is the leading concrete service failure;
DNS/LDAP warnings also occur in usable sessions and do not identify the cause.
A bounded read-only capture is available for manual use:

```sh
python3 scripts/capture-dock-diagnostics.py --seconds 120
```

Run as the logged-in user, never with sudo. This does not reconnect devices or
change app/settings/network state. The recording phase is 1–300 seconds; inventory
and final snapshots have separate bounded deadlines. Ctrl-C/SIGTERM retains partial
evidence and stops owned children. New private output folders default to
`~/Code Support/Tweaks/diagnostics/`; existing folders are rejected. Logs and
preferences may contain private data. Exit 1 and `manifest.json` identify partial
evidence, including protected WindowServer samples unavailable without separate
administrator authorization; cancellation exits 130. No dock reconnect is currently
authorized, and healthy-session samples cannot establish the earlier freeze's cause.
Capture includes network/directory/accessory logs and before/after USB inventory.
Protected directory/VPN daemon samples can also be unavailable. The one authorized
iPhone insertion stayed responsive, with GlobalProtect reported disconnected at the
post-insertion check; it does not establish a fix or a VPN-on comparison.

## Performance benchmarks

```sh
./scripts/benchmark.sh
./scripts/profile-file-work.sh
```

Runs optimized package and app benchmarks sequentially, with local logs under
`.build/validation/`. It measures cold Finder metadata lookup, cached lookups,
10,000-path cleaning, render polling, link cleaning, and Downloads scans/completion
checks using 10,000-file temporary folders. App results include median/p95 wall
latency and process CPU time after warm-up. Package benchmarks are
opt-in and are skipped by ordinary `swift test`. Release app tests need
`ENABLE_TESTABILITY=YES`; the script supplies it without changing release settings.

The file-work profile measures main-queue scheduling delay, main-thread CPU, and
elapsed time for 100 newly finished downloads and a ZIP containing 2,000 files.
It uses one warm-up and five measured repetitions; ordinary tests skip it.

See the [file-work profiling results](docs/file-work-profile-2026-10-12.md),
[earlier performance results](docs/performance-2026-10-12.md), and
[initial validation report](docs/validation-2026-10-12.md) for measurements,
regression fixes, and the live checks still outstanding.

See [the five-feature validation report](docs/features-2026-10-12.md) for the new
layouts, volume limits, image actions, safe eject, and duplicate review, including
hardware and installed-extension checks still outstanding.

## App updates

Sparkle checks [erikrole/tweaks](https://github.com/erikrole/tweaks/releases) on normal launches (Release builds, at most once an hour) and shows available updates in its own window. It never downloads an update without asking. Use **Check for Updates…** in the app menu or under **General → Updates**.

**Install updates on quit** is off unless you turn it on. With it enabled, a normal quit can prepare an update Sparkle has already offered, once Tweaks finishes its busy and restore checks. Logout, restart, and shutdown never start an update.

## Version history

See [CHANGELOG.md](CHANGELOG.md) for each release's changes and
[releasing](docs/releasing.md) for release evidence.

[Tweaks 0.1.15](https://github.com/erikrole/tweaks/releases/tag/v0.1.15), build 19,
shipped fixes from an independent review of 0.1.14 on December 12, 2026: share
identity, share addresses, installer checks and Keep Awake. The exact notarized
app was installed over 0.1.14. A live Sparkle update was not run.

[Tweaks 0.1.14](https://github.com/erikrole/tweaks/releases/tag/v0.1.14), build 18,
shipped the per-tweak audit and Keep Awake fixes on December 11, 2026. The exact
notarized app was installed over 0.1.13 and resumed the running Keep Awake
session. A live Sparkle update from 0.1.13 was not run.

[Tweaks 0.1.13](https://github.com/erikrole/tweaks/releases/tag/v0.1.13), build 17,
shipped Sparkle on December 11, 2026. The installed classic 0.1.12 updated and
relaunched from Applications; Finder Sync remained enabled on version 0.1.13.
An isolated logout-reason quit left the previous build installed, and an
approved ordinary quit installed the exact notarized candidate.

[Tweaks 0.1.12](https://github.com/erikrole/tweaks/releases/tag/v0.1.12), build 16,
was published November 29, 2026 as the last release using the classic AppUpdater
ZIP updater. The Apple Silicon ZIP requires macOS 27 or later, is Developer
ID-signed, notarized and stapled, and comes from source
`f936418b126a845fc5f8cea7de7817af439b2842`. A SHA-256 checksum is attached to the
release.

[Version 0.1.7](docs/dock-hang-2026-10-22.md) is Developer ID-signed, notarized,
stapled and installed locally as build 10, from source `7222203`. It repairs a
confirmed network-context release crash; the CalDigit incident's full system
freeze remains unattributed and physical reconnect acceptance is open.
The [0.1.6 release](docs/status-controls-2026-10-22.md) adds live feature
status, Keep Awake durations and expanded pause controls while preserving existing
settings and shortcuts. The [0.1.5 native Settings rebuild](docs/native-settings-2026-10-22.md)
introduced the AppKit sidebar and grouped pages. The [0.1.4 audio and actions release](docs/audio-actions-2026-10-22.md)
introduced consolidated audio limits, immediate link actions, temporary pause and
session history.

The [0.1.3 share recovery report](docs/share-recovery-2026-10-20.md) records bounded
mounts, dock/VPN retries and guarded recovery, plus the 2026-10-21 hardening pass.
That report includes the earlier Developer ID-signed build 6 and its NAS-access
verification. Live
unplug/stall testing remains deferred while Adobe has files open on the share.

The [0.1.1 repair report](docs/repair-2026-10-17.md) records fixes and verification
for every confirmed defect in the [2026-10-17 audit](docs/verification-2026-10-17.md).
Build 3 (source `8ff89bc`) was signed, notarized and installed locally.
Hardware, network and physical-input acceptance remain separate from fixture tests.

## License

Tweaks is released under the MIT License.
