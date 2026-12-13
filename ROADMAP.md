# Tweaks roadmap

## Current state

[0.1.15](https://github.com/erikrole/tweaks/releases/tag/v0.1.15) (build 19, tag
on `a6a4ed9`) shipped fixes from an independent review of 0.1.14: share identity by
server, share addresses without passwords, installer identity rechecks, and Keep
Awake dimmer, power-only, panel Dim now and link fixes.

Unreleased on `main`: the remaining findings from that review (see
[CHANGELOG](CHANGELOG.md)). The menu bar rules also need matching local companion builds. Verify physical dock, battery and backup transitions before release. Not
done: a Retry control and a progress-based timeout for large archives, English-only
notification action names, the Play-key timing heuristic for Music, and Caps Lock
retry when a keyboard reconnects while the tweak is off. None of the new behaviour
has been exercised live (sleep, lock screen, shares, audio hardware, Finder,
Overcast).

[0.1.14](https://github.com/erikrole/tweaks/releases/tag/v0.1.14) (build 18, tag
on `e32e79f`) shipped the per-tweak audit fixes (copied-link encoding and
clipboard restore, strict `tweaks://awake` link parsing, sleep eject through
`SafeEjectEngine` with no per-volume fallback, green-button pass-through,
hardware-only wake volume, pause dates, Inspect Media retry/refresh and alpha
detection, clearer Settings descriptions) and the Keep Awake switch, shortcut and
panel fixes. See [CHANGELOG](CHANGELOG.md). The notarized app is installed on the
MacBook Pro; a live Sparkle update from 0.1.13 was not run.

[0.1.13](https://github.com/erikrole/tweaks/releases/tag/v0.1.13) (build 17, tag
on `c128ad4`) moved updates to Sparkle through the `AppUpdaterSparkle` product.
Sparkle shows its own update window; **Install updates on quit** stays optional.
The installed classic 0.1.12 updated to it and relaunched from Applications, with
Finder Sync still enabled. An isolated logout-reason quit left the previous build
installed, and an approved ordinary quit installed the notarized candidate.

[0.1.12](https://github.com/erikrole/tweaks/releases/tag/v0.1.12) (build 16) was the
last classic AppUpdater release, from source `f936418b126a845fc5f8cea7de7817af439b2842`.
It added video-aware Away, lock-screen display sleep, Keep Awake relaunch resume,
launch-time `tweaks://` links, Settings search and update controls, bounded
subprocesses, `SCDynamicStore` context lifetime guards, grouped multi-partition
sleep eject, and the fixes from the [2026-11-29 audit](docs/audit-2026-11-29.md).

[0.1.11](https://github.com/erikrole/Tweaks/releases/tag/v0.1.11) was published from source
`105d1c94bda92e016da80327364d90a58f69de13`. The arm64 ZIP is Developer ID-signed,
notarized and stapled. The exact pinned updater selected the public release over
0.1.10, downloaded it and passed its signature/version/Gatekeeper preparation in
an isolated temporary destination, without swapping the running app.

0.1.11 (build 15) adds Send to Overcast to the existing Finder menu and Files &
Finder page. The host reviews MP3/M4A selections, uses a dedicated Overcast web
session, and sends only after the user's Upload click. It confirms new episode
links, supports sequential batches, and guards quit/updates while uploading.
Debug and Release app suites pass 199 tests (2 expected skips); the Finder package
passes its request/path/metadata checks. Installed build 15 passes the live Finder
handoff and retains its QR-authenticated account session after relaunch. A live
two-file batch uploaded both MP3 and M4A test tones and confirmed each item in
Overcast. iPhone appearance/playback has not been observed.
See [verification](docs/overcast-2026-11-07.md).

0.1.10 pinned AppUpdater to its quiet pill update notice.

[0.1.8](https://github.com/erikrole/tweaks/releases/tag/v0.1.8), published
October 23, added AppUpdater ZIP support. macOS 27, signing, notarization,
fresh-extraction Gatekeeper checks, and the public update feed were verified.

Version 0.1.7 repairs the confirmed SystemConfiguration context-release crash found
during investigation of the CalDigit TS5 Plus incident. The reported system freeze
and earlier WindowServer display timeouts remain unattributed; physical dock
acceptance is still open. See [the incident report](docs/dock-hang-2026-10-22.md).
The expanded same-boot timeline includes an LG hotplug out/in sequence, later
WindowServer fence timeout after Tweaks died, and a Bluetooth watchdog restart.
A manual bounded diagnostic collector is prepared and checked against the stable
session. Reconnection remains deferred at the user's instruction; no additional
app behavior or saved preferences changed during the follow-up.
Independent Astra review found matching graphics warnings in the usable
post-reboot session, so they are not a unique full-freeze signature. The confirmed
Tweaks crash remains the only precisely identified defect; later server-side
scene cleanup is a possible contributor, not a demonstrated cause.
The user confirms pointer motion with unresponsive apps; keyboard responsiveness
is unknown. Astra now prioritizes a shared session/input or presentation stall over
a menu-bar-only failure, without identifying the faulty component.
The user reports months of recurrence before the TS5, only with GlobalProtect
connected/reconnecting, including intermittent iOS insertion triggers. An older
directory-service watchdog proves dispatch-thread exhaustion, making identity
dependencies the strongest concrete lead. DNS/LDAP errors also occur during usable
startup. A single captured iPhone insertion stayed responsive with GlobalProtect
reported disconnected afterward; no controlled VPN-off comparison or fix is established.

Version 0.1.6 adds live feature status, a compact Activity overview, native Keep
Awake duration/app/time controls, and expanded pause controls with an unassigned
pause/resume shortcut. Existing settings and shortcuts are preserved. See
[status and control verification](docs/status-controls-2026-10-22.md) for checks
and the physical-device acceptance boundaries.

Version 0.1.5 rebuilds Settings with a native source-list sidebar, nine focused
pages, semantic system colors, grouped AppKit controls and a resizable window.
Standard Settings/Edit/Window menus support keyboard navigation and text editing.
Existing preferences and background behavior are retained; shortcut recording
cancels on navigation, focus loss and close. See
[native Settings verification](docs/native-settings-2026-10-22.md).

Version 0.1.4 consolidates audio controls while preserving existing preferences,
adds session-only recent actions and a 30-minute file/link automation pause, and
adds immediate copied-link cleaning with guarded restore and site exclusions.
The new manual cleaning shortcut is unassigned. Release checks and installed
verification are recorded in [the release report](docs/audio-actions-2026-10-22.md).

Version 0.1.3 adds bounded work-share mounts and conservative recovery for the
verified macOS SMB account-lookup hang. Dock, VPN route/DNS and wake events trigger
retries; the normal share path is reused when an empty macOS mount reservation
remains. Active network shares are never force-unmounted for recovery. Debug validation passes 144 discovered tests (two skips, zero failures), the
Finder package passes 19 tests, and Release benchmarks pass. Build 5 is signed,
notarized and installed with existing preferences, Accessibility trust and active
NAS access preserved; see [share recovery](docs/share-recovery-2026-10-20.md).

Version 0.1.2 adds an opt-in Network setting to move a Wi-Fi-bound GlobalProtect
VPN to ready wired Ethernet on USB or Thunderbolt docks. Wi-Fi is restored after
the handoff. Dock detection uses active Ethernet interfaces rather than vendor
names or a fixed port number; the Satechi and CalDigit TS5 Plus follow the same
path. See [implementation and verification](docs/ethernet-handoff-2026-10-20.md).
Build 4 was signed, notarized, and installed locally with existing preferences and
Accessibility trust preserved. Debug app tests (130 discovered, three skips),
19 Finder package tests, and required benchmarks pass. A live Satechi Ethernet
network-service transition moved GlobalProtect automatically and restored Wi-Fi.
The CalDigit at work requires its own physical acceptance check.

Version 0.1.1 repairs all ten confirmed defects from the
[2026-10-17 audit](docs/verification-2026-10-17.md), with permanent regressions for
settings construction, preference migration, physical-key conflicts, per-keyboard
restoration, Downloads scoping/deferral, recoverable app replacement, channel-only
volume controls and share recovery through cancellation/late unmounts. Activity
estimates and delayed clipboard cleanup now have accurate wording. See the
[repair report](docs/repair-2026-10-17.md) for checks and installation evidence.
Build 3 (source `8ff89bc`) was notarized and installed locally. All five settings
pages, Caps Lock HID restoration, preserved preferences and refreshed Accessibility
trust were checked in the installed app. Debug and Release each pass 121 tests
with three expected skips; final Finder-to-host delivery and physical-device
acceptance remain open below.

The 2026-10-12 validation pass adds repeatable Release benchmarks and regression
coverage for Downloads collisions and watcher restarts. Finder menu metadata no
longer blocks the menu, DMG identity inspection runs off the main actor, and the
embedded extension now follows the app's version settings.

The follow-up performance pass reduces render-poll CPU time by 75%, and reduces
CPU time for 10,000-file Downloads watcher/completion checks by 89%/93% on the
measured host. Both full app configurations pass 59 tests, including the existing
live-share check. See [performance results](docs/performance-2026-10-12.md).

See [validation evidence and boundaries](docs/validation-2026-10-12.md).

The file-work pass moves Downloads discovery, settling checks, renames, invite
preparation/cleanup, archive validation/moves, and remaining DMG filesystem calls
off the main actor. Discovery has its own queue; archive extraction is serialized.
File identity checks protect queued work from changed or replaced paths, and
cancelled sessions cannot process later queued files. See
[file-work profiles](docs/file-work-profile-2026-10-12.md) for the measured results.

Five selected additions are implemented locally: saved layouts per monitor setup,
per-device volume limits, Finder image exports, safe-eject action/shortcut, and
duplicate-download review. New automatic behavior is off by default. The additions
preserve originals and require explicit duplicate-trash actions; their file work
stays off the main actor. Debug and Release each pass 90 tests, including 20 new
feature regressions; two opt-in profiles are skipped. The Finder package passes
17 tests. See [feature validation](docs/features-2026-10-12.md) for checks and the
installation boundary.

## Next validation

- Resolve the dock freeze with contemporaneous blocked-thread evidence during a
  separately authorized test. Compare with Tweaks quit, then isolate the LG
  USB-C-to-DisplayPort path. Review main-thread event-tap/AX, dimming/ColorSync and
  audio discovery work as hardening candidates without assigning causality from
  the existing logs. Capture input delivery and window presentation separately:
  the pointer moved while apps did not respond, and historical keyboard response
  cannot be established. Protected WindowServer capture remains an access boundary;
  repeated stable-session samples cannot reconstruct the earlier failure.
- Prioritize cross-process directory/identity dependencies during attachment and
  VPN/network transitions. Keep healthy-session DNS warnings as counterexamples,
  distinguish USB discovery interfaces from Internet tethering, and preserve the
  exact VPN state/timing of future explicitly authorized comparisons. Protected
  service stacks remain an evidence gap. Do not toggle VPN or reconnect devices
  automatically to reproduce this issue.
- On the updated signed app, verify monitor disconnect/reconnect and matching AX
  windows, USB/Bluetooth audio transitions and rounded volume controls, Finder-to-
  host image requests, and safe eject with both idle and busy multi-volume drives.
  These features have fixture coverage; no real window/audio/eject operations have
  been performed for acceptance yet.
- Exercise Finder menus with the signed extension on a real SMB share, a slow or
  disconnected server, and cloud placeholders; verify both responsiveness and the
  Loading-to-cached-result behavior.
- Validate actual NAS disconnect/reconnect and sleep/wake cycles. The existing
  reachability/already-mounted no-op test passed during the performance follow-up.
- With the updated signed build installed, profile idle CPU, wakeups, memory,
  and live Downloads bursts over a longer period. Controlled Release before/after
  file-work profiles and a short sample of the previously installed app are now
  available; they do not establish battery savings or long-running memory behavior.
- Validate actual Accessibility shortcut delivery, wake/sleep behavior, and DMG
  installation in the signed installed app. Accessibility trust is confirmed;
  it does not by itself establish physical-input acceptance.
- Continue the existing Finder plan's host-app Inspector and share robustness work
  after these measurements; this pass does not change entitlements or distribution.
- On the next Sparkle release, check install-on-quit while Tweaks is busy (Downloads,
  disk-image install, Overcast upload), and the first Sparkle-to-Sparkle update.
- Exercise the unreleased audit fixes in the installed app: sleep eject with idle,
  busy and render-engine-held drives, the after-wake notice, green-button
  pass-through, and wake volume on a hardware-volume output.
