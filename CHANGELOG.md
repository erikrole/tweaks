# Changelog

## Unreleased

- New installations start with all tweaks off, no global shortcuts and no saved
  network shares. Existing installations retain their choices. Accessibility
  reminders appear only when an enabled feature needs permission.
- Keep Awake links have their own switch. A share mounted by IP address no
  longer counts as a match for an unrelated named server with the same export.


- General now groups eight menu bar switches, including the existing mute
  indicator. Battery percentage, Wi-Fi, external displays and Time Machine
  respond to Mac state. Matching builds of Monitor, Refresh and Cutdown
  respond to workload, updates and pending decisions.

The remaining findings from the independent review of 0.1.14:

- **Remind me to reconnect GlobalProtect** is now off unless you turned it on. If
  you never touched the switch, the reminder stops until you enable it.
- Unzip: a damaged, empty or unsafe archive, or one that takes over two minutes, is
  reported and kept instead of failing silently. The file extracted from a
  single-item archive is no longer treated as a new download.
- Calendar invites: a missing Fantastical, an unreadable invite or a failed launch is
  reported. An invite that changes while opening is kept and opened again.
- Duplicate downloads: when the review list is full (100), a new duplicate is
  reported instead of dropped. Updates wait while a duplicate is being trashed.
- Open-file checks: a process or file that can't be fully inspected, for a reason
  other than permissions or having exited, counts as "in use".
- Keep Awake: Away's dimmer no longer dims or reports activity at the lock screen,
  including after a relaunch or a wake that is still locked. If macOS refuses the
  power hold, Settings shows Blocked and the status line says so. The ending-soon
  heads-up names the shortcut only when it registered.
- Stay awake while rendering shows Blocked, and retries, if macOS refuses the hold.
- Sleep: eject before sleep has a 12-second limit and the share check an 8-second
  limit; anything not finished is left connected. The wake notice names every drive
  left connected with its own reason.
- Work shares: after a failed connection the status shows Waiting with the time of
  the next try, without "Connecting". A port in the share address is used for the
  reachability check.
- Ethernet handoff: if Wi-Fi, the dock or the routes change during its checks,
  Wi-Fi is left as it is. A later docking can hand off again once the dock has been
  away for about a minute.
- Device volume limits: removing a device's limit updates its status at once; a
  failed volume watch or mute-on-switch shows Blocked. Wake volume limit: with no
  output at wake, Tweaks waits up to 30 seconds and applies the limit when one
  appears.
- Caps Lock: a keyboard that refuses the change shows Blocked; a failed restore
  stays visible and is retried after wake.
- Block Music launch: turning it off cancels a pending block.
- Green button: a window an app caps below full size restores on the second click;
  a click that can't change the window goes to macOS.
- Shortcuts banners: only the "Running" banner is dismissed; errors stay. Clear
  Notifications checks again briefly for stacks that reveal more.
- Window layouts: a window whose minimized or full-screen state can't be read is
  left alone.
- Notices now appear while Tweaks is in front; notification failures are recorded
  in Recent actions.
- Link cleaning: Amazon rules apply only on Amazon storefronts and remove only
  `ref` and `ref_`, so filters such as `refinements` stay. Excluded sites match with
  a trailing dot. A copy with a format Tweaks can't read is left unchanged.
- Finder: Copy Path copies the items the menu was opened for, and a volume or share
  root is copied as its full path instead of nothing. Inspect Media shows
  Unreadable and retries when the media reader can't load.
- Send to Overcast: a file is confirmed only after it was handed to Overcast; the
  same file selected twice is refused.
- Launch at Login: a login item already waiting for approval is kept on first launch.

## 0.1.15 — 2026-12-12

From an independent review of 0.1.14:

- Work shares: a share counts as connected only when it is mounted from the same
  server (the same name, a short name and its full name, a `.local` name, or a
  numeric address beside a name), not from any server with a share of that name.
  An NFS export is matched by its whole path. A share macOS itself reports as
  already connected under another server name is accepted and not mounted twice.
- Work shares: an address containing a password is refused, with a message, and a
  password in an already saved address is no longer shown in Settings. Only smb,
  afp, nfs and https addresses with a share name are accepted.
- Disk images: an app is replaced only by the same app (matching bundle
  identifier). A copy with no readable developer or version is refused when the
  installed app has one. The installed app and the staged copy are read again
  after you approve and again after the app quits; if either changed, nothing is
  replaced. App details are read from the file, not a cached bundle.

- Keep Awake: starting Away below the battery floor, or on battery with "only while
  plugged in", no longer leaves the screen dimmer running after the session has
  stopped or paused. Switching a session to Away keeps its "only while plugged in"
  choice.
- Keep Awake panel: Dim now (Z, or Option-click Away) keeps the running session's end
  unless you picked a new end in the panel. 0.1.14 fixed this only for links and
  the shortcut.
- `tweaks://awake` links: a parameter with no value (`?minutes`, `?done`, `?app`) and a
  time with a field that isn't a number (`?until=12:bad:30`) are now refused. 0.1.14
  still started a session for these.
- Restore Original: if macOS can't write the original back, the cleaned link is put
  back and the original stays available for another try, instead of an empty
  clipboard.
- Disk images: the downloaded image is moved to the Trash only if it is still the
  file that was mounted. An app that installs but fails to open is reported.
- Unzip: an archive reopened during extraction is left for later, or kept if its
  contents were already published.
- Duplicate downloads: a file that has another hard link anywhere is never offered.
- Quit on last window: a window whose kind can't be read no longer counts as closed.
- Open-file checks treat a truncated descriptor list as "in use".

## 0.1.14 — 2026-12-11

- Copied links: the parameters that stay are kept byte-for-byte (a kept `%2B`
  used to become `+`). If macOS can't write the cleaned link, the original copy is
  put back instead of leaving the clipboard empty.
- `tweaks://awake` links: a link with an unusable time, job or app, or an unknown
  path, is ignored with a message and leaves the running session alone (it used to
  start a 12-hour session). A trailing slash is accepted. A bare `tweaks://awake`
  still starts the 12-hour default. `?app=` takes a bundle identifier.
- Eject before sleep runs the same checks as manual safe eject. The old per-volume
  fallback is gone: if drives can't be inspected, nothing is ejected. The
  after-wake notice lists each drive left connected with its real reason,
  including a running render engine, and stays silent when no eligible drive was
  mounted.
- Green button: a greyed-out green button (fixed-size windows) and a plain click on
  a full-screen window are left to macOS. Option-click still toggles full screen.
- Wake volume limit: outputs with hardware-only volume are left alone and reported
  as such instead of as a failure, and a wake result no longer replaces the
  device-limit status.
- A pause that ends on another day shows its date as well as the time. An expired
  saved pause deadline is removed at launch.
- Finder Inspect Media: a failed or timed-out read is retried the next time the
  menu opens, and a result older than 30 seconds is read again while the previous
  one stays visible. Video alpha comes from what the track declares, not from the
  codec name; ProRes 4444 XQ has a readable name.
- Keep Awake: the shortcuts switch now controls the shortcuts only. Turning it off
  no longer ends a running session, and the status shows a session started from a
  link or Settings instead of "Off".
- Keep Awake: holding the shortcut to switch from Screen stays on to Away, and Dim
  now, keep the session's end time or app instead of making it open-ended.
- Keep Awake panel: the arrow keys move only between the two mode cards. Left and
  right could select the hidden Stop item, so Return stopped the session with
  nothing highlighted, and up and down did nothing.
- The Keep Awake "ending soon" pill names the assigned shortcut, or leaves the hint
  out when none is assigned or the switch is off.
- A quit cancelled by an update or an Overcast upload no longer leaves the next
  Dock quit armed.
- Choosing more than 20 images, or an unusable Overcast selection, from Settings
  now shows a message.
- Settings descriptions now say that disk-image installs open the app and refuse
  apps that fail Gatekeeper, are older or come from a different developer; that
  drives and shares stay connected while in use or while a render engine runs;
  that a running render engine counts as busy for "Stay awake while rendering";
  and that safe eject lists processes.
- Removed unused code: the `Choice` type, `JobCondition` title/detail/symbol, an
  unreferenced Settings action and an unread notification counter.

## 0.1.13 — 2026-12-11

- Updates now come through Sparkle (the `AppUpdaterSparkle` product of
  `app-updater`), which shows available updates in its own window and never
  downloads without asking.
- The **Update automatically** switch and the update status line are gone from
  General. Install updates on quit remains optional and off by default. Logout,
  restart, and shutdown do not start updates.

## 0.1.12 — 2026-11-29

Last release using the classic AppUpdater ZIP updater.

- Add a sidebar keyword filter in Settings, live update status/actions and an Install updates on quit option in General, and an Open Login Items button when login-item approval is needed.
- Pin AppUpdater to `e40e410da1362a5fd4b88f5b479b34af9c530d5b` (replaced by Sparkle in 0.1.13).
- Bound Keep Awake link durations so an enormous value can't crash the countdown,
  stop rewriting links that only had surrounding whitespace, keep folded invite
  lines intact, and never add `/Volumes` itself as a Finder Sync root.
- Guard `SCDynamicStore` context lifetimes in Ethernet handoff and VPN reminders with retain/release boxes, bound `diskutil`/`ditto`/`hdiutil`/`spctl` subprocesses with timeouts, group multi-partition external drives before sleep eject, and refresh Quick Image Actions when new files are chosen in Finder.
- When the screen saver is set to Never, Away stops declaring synthetic user activity so the macOS keyboard backlight can time out.
- Away leaves keyboard backlighting to macOS. Pending brightness restores from older builds still work.
- Away no longer dims the screen while another app keeps the display on for video.
  `caffeinate -d` holds and Tweaks' own hold are ignored; Dim now still dims.
- A video that starts while Away is dark brings the screen back. Dim now during
  playback stays dark.
- Away at the lock screen holds only the Mac awake, so the lock screen can sleep
  instead of staying lit all night. Unlocking takes the display hold back.
- Keep Awake sessions survive a Tweaks relaunch (reinstall, update, crash, restart).
  Stopping it, or an end condition, forgets the session; expired ones don't resume.
- Turning off "keep display on" during Away no longer lets the screen sleep and lock.
- A tweaks:// link that launches Tweaks is no longer dropped.

## 0.1.11 — 2026-11-07

- Add Send to Overcast to Finder and Files & Finder. Review downloaded MP3/M4A
  files, sign in once using Overcast's QR or email flow, and upload from Tweaks.
- Send batches sequentially, confirm new uploaded items, and guard quit and
  updates while uploading. Stop/failed batches require review before retrying.
- Preserve Finder action file selections with menu tags across Finder's process
  boundary. The local Run helper installs cleanly signed builds with backups.
- Publish the signed, notarized Apple Silicon update through the existing updater.

See [verification and remaining acceptance checks](docs/overcast-2026-11-07.md).

## 0.1.10 — 2026-11-06

- Pin AppUpdater to its quiet pill update notice.

## 0.1.9 — 2026-10-26

- Install stable updates automatically at launch (Settings > General > Update automatically, on by default). A failed update stops retrying after two tries.

## 0.1.8 — 2026-10-23

- Add signed ZIP self-updates through AppUpdater, preserving save and busy safeguards.
- Publish a notarized Apple Silicon release requiring macOS 27 or later.

## 0.1.6 — 2026-10-22

- Show live feature status and a compact Activity overview, including network
  reconnects, pending recovery, permissions, shortcuts, volume and render holds.
- Add Keep Awake durations, a chosen end time and a chosen running app to Settings
  and the menu-bar panel, preserving existing shortcut behavior and defaults.
- Add 15/30/60-minute and chosen-time automation pauses, plus an optional unassigned
  pause/resume shortcut. Saved switches and existing assignments are unchanged.
- Guard late network status callbacks, retain chosen-app launch identity, and
  update visible countdowns independently of the menu-bar countdown preference.

See [verification and release status](docs/status-controls-2026-10-22.md).

## 0.1.5 — 2026-10-22

- Rebuild Settings with native sidebar navigation, grouped controls, system
  appearance and a resizable window. Give Audio, Copied Links, Shortcuts and
  Activity dedicated pages while preserving every existing control and preference.
- Add standard Settings, Edit and Window menus, including ⌘, to open Settings,
  ⌘W to close it and the explicit ⌘Q Quit command.
- Cancel shortcut recording when switching panes, changing windows or closing
  Settings so hidden controls cannot capture later keystrokes.

See [validation and release status](docs/native-settings-2026-10-22.md).

## 0.1.4 — 2026-10-22

- Consolidate wake and per-device volume controls, with a configurable default
  wake maximum and existing switches and device rules preserved.
- Pause automatic Downloads, disk-image offers and link cleaning for 30 minutes
  without changing saved feature choices; retain the deadline across relaunch.
- Show the latest 100 file, link, volume and pause actions in session-only history.
- Clean copied links immediately, restore the original while clipboard ownership
  is unchanged, and exclude selected sites. The optional shortcut is unassigned.

See [validation and release status](docs/audio-actions-2026-10-22.md).

## 0.1.1 — 2026-10-17

- Repair settings construction and page layout, preserving usable share, app and audio controls.
- Preserve configured shares separately from enablement and retain unresolved sleep restores through cancellation, late unmounts and restarts.
- Restore Caps Lock delay per keyboard; detect shortcut conflicts by physical keys and show registration errors.
- Restrict DMG handling to Downloads, retain replaced-app recovery copies, and keep disk images when eject fails.
- Support channel-only audio controls without raising quieter channels.
- Make Option-green explicitly enter/exit supported macOS full screen and retry ZIPs while Archive Utility is busy.
- Explain Keep Awake activity estimates, clipboard timing and busy-drive sleep-eject limits.

Build 3 adds the installed-layout repair and is signed, notarized and installed locally.
See [verification and acceptance boundaries](docs/repair-2026-10-17.md).
