import Foundation
import IOKit.pwr_mgt
import XCTest
@testable import Tweaks

/// Deterministic SplitMix64. A failure prints the failing case's seed. Replay just that
/// case with TWEAKS_PROPERTY_SEED=<seed> (TEST_RUNNER_TWEAKS_PROPERTY_SEED under
/// xcodebuild); TWEAKS_PROPERTY_RUNS widens the search.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

enum Property {
    static let baseSeed: UInt64 = 0x7EA4_5EED
    static var replaySeed: UInt64? {
        ProcessInfo.processInfo.environment["TWEAKS_PROPERTY_SEED"].flatMap(UInt64.init)
    }
    static var runs: Int {
        ProcessInfo.processInfo.environment["TWEAKS_PROPERTY_RUNS"].flatMap(Int.init) ?? 500
    }

    /// Runs `body` with fresh generators; the failure message names the seed and case.
    static func check(_ name: String, runs: Int = Property.runs, file: StaticString = #filePath, line: UInt = #line,
                      _ body: (inout SeededGenerator) -> String?) {
        var outer = SeededGenerator(seed: baseSeed ^ name.hashValueStable)
        let seeds = replaySeed.map { [$0] } ?? (0..<runs).map { _ in outer.next() }
        for (index, caseSeed) in seeds.enumerated() {
            var rng = SeededGenerator(seed: caseSeed)
            if let failure = body(&rng) {
                XCTFail("\(name) failed on case \(index): \(failure). Replay: TWEAKS_PROPERTY_SEED=\(caseSeed)", file: file, line: line)
                return
            }
        }
    }
}

extension String {
    /// FNV-1a: `hashValue` is randomized per process, which would make seeds unreplayable.
    var hashValueStable: UInt64 {
        utf8.reduce(0xCBF2_9CE4_8422_2325) { ($0 ^ UInt64($1)) &* 0x100_0000_01B3 }
    }
}

extension RandomNumberGenerator {
    mutating func pick<T>(_ values: [T]) -> T { values[Int.random(in: 0..<values.count, using: &self)] }
    mutating func bool() -> Bool { Bool.random(using: &self) }
    mutating func volume() -> Float {
        pick([0, 1, 0.5, 0.4, 0.401, 0.399, Float.random(in: 0...1, using: &self), Float.random(in: -0.5...1.5, using: &self),
              .nan, .infinity, -.infinity])
    }
    mutating func word(_ alphabet: String = "abcdefghijklmnopqrstuvwxyz0123456789_-", length: ClosedRange<Int> = 1...8) -> String {
        let characters = Array(alphabet)
        return String((0..<Int.random(in: length, using: &self)).map { _ in pick(characters) })
    }
}

// MARK: - Keep Awake

@MainActor
final class KeepAwakePropertyTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func numberText(_ rng: inout SeededGenerator) -> String {
        rng.pick(["inf", "-inf", "infinity", "nan", "1e999", "1e300", "-5", "0", "0.0001", "abc", "",
                  String(Double.random(in: -1e6...1e6, using: &rng)), String(Int.random(in: -100...100_000, using: &rng)),
                  String(Double.greatestFiniteMagnitude), "527040", "527041", "8784", "8785"])
    }

    /// Counterexample before the fix: `tweaks://awake?minutes=inf` produced an infinite
    /// end date and `countdown` trapped converting it to Int.
    func testLinkDurationsAreFiniteBoundedAndNeverTrapTheCountdown() {
        Property.check("keepawake.until") { rng in
            let minutes = rng.bool() ? numberText(&rng) : nil
            let hours = rng.bool() ? numberText(&rng) : nil
            let time = rng.bool() ? rng.pick(["18:30", "24:00", "00:00", "7:5", "x:y", "18:30:00", "-1:10"]) : nil
            guard let until = KeepAwake.until(minutes: minutes, hours: hours, time: time, now: now) else { return nil }
            guard case let .date(end) = until else { return "non-date result \(until)" }
            let interval = end.timeIntervalSince(now)
            guard interval.isFinite, interval > 0, interval <= KeepAwake.maximumLinkDuration + 24 * 3600 else {
                return "minutes=\(minutes ?? "nil") hours=\(hours ?? "nil") time=\(time ?? "nil") gave \(interval)s"
            }
            _ = KeepAwake.countdown(until: until, now: now)
            return nil
        }
    }

    func testCountdownNeverTrapsForAnyStoredDate() {
        Property.check("keepawake.countdown") { rng in
            let offset = rng.pick([Double.random(in: -1e7...1e7, using: &rng), 1e300, -1e300, 0, 59, 60, 3599, 3600])
            let label = KeepAwake.countdown(until: .date(now.addingTimeInterval(offset)), now: now)
            guard let label, label.hasSuffix("m") else { return "label \(label ?? "nil") for \(offset)" }
            return offset <= 0 && label != "0m" ? "past date showed \(label)" : nil
        }
    }

    func testAssertionTypeMatchesItsTruthTable() {
        for display in [false, true] { for away in [false, true] { for locked in [false, true] {
            let expected = display && !(away && locked) ? kIOPMAssertPreventUserIdleDisplaySleep : kIOPMAssertPreventUserIdleSystemSleep
            XCTAssertEqual(KeepAwake.assertionType(keepsDisplayOn: display, dimsWhenIdle: away, locked: locked), expected,
                           "display=\(display) away=\(away) locked=\(locked)")
        } } }
    }

    func testSavedSessionsResumeOnlyWhileTheirConditionHolds() {
        Property.check("keepawake.resumable") { rng in
            let launched = rng.bool() ? now.addingTimeInterval(-Double.random(in: 0...1e5, using: &rng)) : nil
            let reportedLaunch = rng.bool() ? launched : launched.map { $0.addingTimeInterval(rng.pick([-1, 1, 3600])) }
            let running = rng.bool()
            let until: KeepAwake.Until = rng.pick([
                .indefinitely,
                .date(now.addingTimeInterval(Double.random(in: -1e4...1e4, using: &rng))),
                .appQuits(pid: 42, name: "App", launched: launched),
            ])
            let saved = KeepAwake.Saved(until: until, keepsDisplayOn: rng.bool(), onlyOnPower: rng.bool(), dimsWhenIdle: rng.bool())
            let result = KeepAwake.resumable(saved, now: now, isRunning: { $0 == 42 && running }, launchDate: { _ in reportedLaunch })
            let expected: Bool = switch until {
            case .indefinitely: true
            case let .date(end): now < end
            case let .appQuits(_, _, launched): running && (launched == nil || reportedLaunch == launched)
            case .done: true
            }
            if (result != nil) != expected { return "\(until) running=\(running) reported=\(String(describing: reportedLaunch))" }
            if let result, result != saved { return "resumed session changed" }
            guard let data = try? JSONEncoder().encode(saved), let decoded = try? JSONDecoder().decode(KeepAwake.Saved.self, from: data),
                  decoded == saved else { return "Saved does not round-trip" }
            return nil
        }
    }
}

// MARK: - Away

@MainActor
final class AwayPropertyTests: XCTestCase {
    func testDisplayHoldDetectionMatchesItsModel() {
        Property.check("away.holdsDisplayOn") { rng in
            let me: pid_t = 7
            var byProcess: [pid_t: [[String: Any]]] = [:]
            var expected = false
            for _ in 0..<Int.random(in: 0...5, using: &rng) {
                let pid = pid_t(rng.pick([7, 8, 9, 100]))
                var list = byProcess[pid] ?? []
                for _ in 0..<Int.random(in: 0...3, using: &rng) {
                    var assertion: [String: Any] = [:]
                    let type = rng.pick(["PreventUserIdleDisplaySleep", "NoDisplaySleepAssertion", "PreventUserIdleSystemSleep",
                                         "InternalPreventDisplaySleep", "", "none"])
                    if type != "none" { assertion["AssertType"] = type }
                    let level: Int? = rng.pick([0, 255, nil])
                    if let level { assertion["AssertLevel"] = level }
                    let name: String? = rng.pick(["Safari", "caffeinate", "zoom.us", nil])
                    if let name { assertion["Process Name"] = name }
                    list.append(assertion)
                    if pid != me, IdleDimmer.displayHoldTypes.contains(type), level != 0, name != "caffeinate" { expected = true }
                }
                byProcess[pid] = list
            }
            let result = IdleDimmer.holdsDisplayOn(byProcess, excluding: me)
            if result != expected { return "\(byProcess)" }
            // Metamorphic: anything Tweaks itself holds never changes the answer.
            var withMine = byProcess
            withMine[me, default: []].append(["AssertType": "PreventUserIdleDisplaySleep", "AssertLevel": 255])
            return IdleDimmer.holdsDisplayOn(withMine, excluding: me) == result ? nil : "own hold changed the result"
        }
    }

    func testVideoWakesOnlyForANewHold() {
        for atDim in [false, true] { for now in [false, true] {
            XCTAssertEqual(IdleDimmer.videoShouldWake(heldAtDim: atDim, heldNow: now), now && !atDim)
        } }
    }

    @MainActor
    func testLegacyKeyboardRestoreOnlyWritesToPresentDarkKeyboardsAndOnlyForgetsVerifiedOnes() {
        Property.check("away.legacyKeyboard") { rng in
            var levels: [String: Float] = [:]
            for _ in 0..<Int.random(in: 0...6, using: &rng) {
                let key = rng.pick(["1", "2", "3", "x", "-1", "18446744073709551615", "4"])
                levels[key] = rng.pick([Float(0.5), 0.2, 1, 0, -0.1, 1.5, .nan, 0.004])
            }
            let present = Set((0..<Int.random(in: 0...4, using: &rng)).map { _ in UInt64(rng.pick([1, 2, 3, 9])) })
            var current: [UInt64: Float] = [:]
            for id in present { current[id] = rng.pick([0, 0, 0.3, .nan, -1]) }
            let writeSucceeds = rng.bool(), verifies = rng.bool()
            var writes: [UInt64] = []
            var after: [UInt64: Float] = [:]
            let remaining = LegacyKeyboardBacklightRestore.recover(levels, present: present) { id in
                after[id] ?? current[id] ?? 0
            } restore: { id, level in
                writes.append(id)
                if writeSucceeds { after[id] = verifies ? level : level / 2 + 0.2 }
                return writeSucceeds
            }
            for id in writes {
                guard present.contains(id), current[id] == 0 else { return "wrote to \(id) with current \(String(describing: current[id]))" }
            }
            for (key, level) in remaining where levels[key] != level { return "remaining changed a level for \(key)" }
            for key in levels.keys where remaining[key] == nil {
                let valid = UInt64(key) != nil && levels[key]!.isFinite && levels[key]! > 0 && levels[key]! <= 1
                guard valid else { continue }
                let id = UInt64(key)!
                guard present.contains(id) else { return "forgot absent keyboard \(key)" }
                let brighter = (current[id] ?? 0) > 0
                let verified = writes.contains(id) && writeSucceeds && verifies
                if !brighter && !verified { return "forgot \(key) without a verified restore" }
            }
            return nil
        }
    }
}

// MARK: - Audio

final class AudioPropertyTests: XCTestCase {
    func testTargetNeverRaisesAndIsMonotoneInTheLimit() {
        Property.check("audio.target") { rng in
            let current = rng.volume(), maximum = rng.volume(), larger = rng.volume()
            guard let target = DeviceVolumeRule.target(current: current, maximum: maximum) else {
                let limit = min(1, max(0, maximum))
                return current.isFinite && maximum.isFinite && current > limit ? "no cap for \(current) over \(maximum)" : nil
            }
            guard target.isFinite, target >= 0, target <= 1, target < current else { return "target \(target) for \(current), \(maximum)" }
            if larger.isFinite, larger >= maximum, let other = DeviceVolumeRule.target(current: current, maximum: larger), other < target {
                return "raising the limit lowered the target"
            }
            return nil
        }
    }

    func testChannelCapNeverRaisesOrTouchesQuieterChannels() {
        Property.check("audio.channelCap") { rng in
            let elements = (0..<Int.random(in: 0...4, using: &rng)).map(UInt32.init)
            var values: [UInt32: Float] = [:]
            for element in elements where rng.pick([true, true, true, false]) { values[element] = rng.volume() }
            let limit = rng.volume()
            var writes: [UInt32: Float] = [:]
            let failing = rng.bool() ? elements.randomElement(using: &rng) : nil
            let ok = AudioVolumeChannels.cap(limit, elements: elements, read: { values[$0] }) { element, value in
                writes[element] = value
                return element != failing
            }
            for (element, value) in writes {
                guard let before = values[element], before.isFinite, value < before else { return "raised or invented channel \(element)" }
                guard value <= min(1, max(0, limit)) else { return "wrote \(value) above \(limit)" }
            }
            let unreadable = elements.contains { values[$0].map { !$0.isFinite } ?? true }
            let failed = failing.map { writes[$0] != nil } ?? false
            if ok && (unreadable || failed || !limit.isFinite || elements.isEmpty) { return "reported success despite a failure" }
            return nil
        }
    }

    func testScalarEnforcerNeverWritesAboveTheLimitAndBoundsAttempts() {
        Property.check("audio.scalarEnforcer") { rng in
            var enforcer = VolumeLimitEnforcer()
            let current = Float.random(in: 0...1, using: &rng)
            let maximum = Float.random(in: 0...1, using: &rng)
            let roundUp = rng.pick([Float(0), 0.01, 0.06])
            var attempts = 0
            var device = current
            let result = enforcer.enforce(current: current, maximum: maximum, write: { request in
                attempts += 1
                guard request <= maximum + 0.0001, request >= 0 else { return false }
                device = min(1, request + roundUp)
                return true
            }, read: { device })
            if attempts > 3 { return "\(attempts) attempts" }
            guard current > maximum else { return result == nil && attempts == 0 ? nil : "acted below the limit" }
            switch result {
            case let .applied(value)?: return value <= maximum ? nil : "applied above the limit"
            case .rounded?: return device > maximum ? nil : "reported rounding when within the limit"
            default: return "unexpected \(String(describing: result))"
            }
        }
    }
}

// MARK: - Caps Lock

final class CapsLockPropertyTests: XCTestCase {
    func testOriginalsAreConsumedOnlyAfterSuccessfulRestores() throws {
        Property.check("capslock.originals", runs: 200) { rng in
            let domain = "TweaksCapsProperty-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: domain)!
            defer { defaults.removePersistentDomain(forName: domain) }
            let ids = ["1a", "2b", "3c", "4d"]
            var model: [String: Int] = [:]   // what restore must eventually write
            var boot = "boot-1"
            for _ in 0..<Int.random(in: 1...12, using: &rng) {
                switch Int.random(in: 0..<4, using: &rng) {
                case 0, 1:
                    var current: [String: Int?] = [:]
                    for id in ids where rng.bool() { current[id] = rng.pick([nil, 0, 250_000_000, 100_000_000]) }
                    let before = CapsLockTweak.originals(boot: boot, defaults: defaults)
                    CapsLockTweak.apply(current: current, boot: boot, defaults: defaults) { _, value in value == CapsLockDelay.disabled }
                    let after = CapsLockTweak.originals(boot: boot, defaults: defaults)
                    for (id, value) in before where after[id] != value { return "apply replaced the original for \(id)" }
                    for id in current.keys where after[id] == nil { return "apply lost \(id)" }
                    model = after
                case 2:
                    let present = ids.filter { _ in rng.bool() }
                    let success = Set(present.filter { _ in rng.bool() })
                    var written: [String: Int] = [:]
                    CapsLockTweak.restore(ids: present, boot: boot, defaults: defaults) { id, value in
                        written[id] = value
                        return success.contains(id)
                    }
                    let after = CapsLockTweak.originals(boot: boot, defaults: defaults)
                    for (id, value) in written where model[id] != value { return "restored \(id) to \(value), not \(String(describing: model[id]))" }
                    for (id, value) in model {
                        let consumed = written[id] != nil && success.contains(id)
                        if consumed != (after[id] == nil) { return "\(id) consumed=\(consumed) but stored=\(String(describing: after[id]))" }
                        if !consumed && after[id] != value { return "\(id) original changed" }
                    }
                    model = after
                default:
                    boot = rng.pick(["boot-1", "boot-2"])
                    if CapsLockTweak.originals(boot: boot, defaults: defaults).isEmpty == false,
                       defaults.string(forKey: CapsLockTweak.bootKey) != boot {
                        return "read originals from another boot"
                    }
                    model = CapsLockTweak.originals(boot: boot, defaults: defaults)
                }
            }
            return nil
        }
    }
}

// MARK: - Links and invites

@MainActor
final class LinkPropertyTests: XCTestCase {
    private func link(_ rng: inout SeededGenerator) -> (String, [URLQueryItem]) {
        let host = rng.pick(["example.com", "www.youtube.com", "x.com", "www.amazon.com", "news.site.org", "open.spotify.com", "linkedin.com"])
        var items: [URLQueryItem] = []
        for _ in 0..<Int.random(in: 1...6, using: &rng) {
            let name = rng.pick(["utm_source", "UTM_Medium", "fbclid", "gclid", "si", "q", "page", "id", "s", "t", "ref_", "refinements",
                                 "v", "list", "keep", rng.word()])
            items.append(URLQueryItem(name: name, value: rng.bool() ? rng.word("abc123%20+") : nil))
        }
        var components = URLComponents()
        components.scheme = rng.pick(["https", "http"])
        components.host = host
        components.path = rng.pick(["", "/", "/watch", "/a/b"])
        components.queryItems = items
        return (components.string!, items)
    }

    func testCleaningIsIdempotentAndOnlyEverRemovesParameters() {
        Property.check("link.clean") { rng in
            let (text, items) = link(&rng)
            guard let cleaned = LinkCleaner.clean(text) else { return "rejected generated link \(text)" }
            guard LinkCleaner.clean(cleaned) ?? cleaned == cleaned else { return "not idempotent: \(text) → \(cleaned)" }
            let kept = URLComponents(string: cleaned)?.queryItems ?? []
            // The output is an order-preserving subsequence of the input.
            var remaining = items[...]
            for item in kept {
                guard let index = remaining.firstIndex(of: item) else { return "\(item) was rewritten or reordered in \(cleaned)" }
                remaining = remaining[remaining.index(after: index)...]
            }
            // Site rules apply only on their own site; elsewhere only global tracking names go.
            let site = LinkCleaner.siteKey(for: URLComponents(string: text)!.host!)
            for item in items {
                let name = item.name
                let removable = !(LinkCleaner.keepOnSites[site]?.contains(name) ?? false)
                    && (name.lowercased().hasPrefix("utm_") || LinkCleaner.trackingParameters.contains(name)
                        || (LinkCleaner.siteParameters[site]?.contains(name) ?? false))
                if kept.contains(item) == removable { return "\(name) on \(site): removable=\(removable) but kept=\(kept.contains(item))" }
            }
            return nil
        }
    }

    /// Counterexample before the fix: a copied link with a trailing newline and no
    /// tracking parameters was rewritten and reported as cleaned.
    func testWhitespaceAloneIsNeverAReplacement() {
        Property.check("link.replacement") { rng in
            let (text, _) = link(&rng)
            guard let cleaned = LinkCleaner.clean(text) else { return nil }
            let padded = rng.pick(["", " ", "\n", "\r\n", "\t "]) + text + rng.pick(["", "\n", " ", "\r\n"])
            let replacement = LinkCleaner.replacement(for: padded)
            if cleaned == text { return replacement == nil ? nil : "\(padded.debugDescription) rewritten without a change" }
            return replacement == cleaned ? nil : "expected \(cleaned), got \(String(describing: replacement))"
        }
    }

    func testAlarmRemovalDropsExactlyTheAlarmBlocks() {
        Property.check("invite.alarms") { rng in
            var input: [String] = ["BEGIN:VCALENDAR", "BEGIN:VEVENT"]
            var expected = input
            for _ in 0..<Int.random(in: 0...6, using: &rng) {
                switch Int.random(in: 0..<4, using: &rng) {
                case 0:
                    let alarm = [rng.pick(["BEGIN:VALARM", "begin:valarm", "BEGIN:VALARM "]), "TRIGGER:-PT15M", "ACTION:DISPLAY",
                                 rng.pick(["END:VALARM", "end:VALARM"])]
                    input += alarm
                case 1:
                    let line = "DESCRIPTION:" + rng.word("abc \u{2028}\u{85}:;", length: 0...20)
                    input.append(line); expected.append(line)
                case 2:
                    // A folded continuation whose text reads like a component boundary.
                    let lines = ["DESCRIPTION:see", rng.pick([" BEGIN:VALARM", "\tEND:VEVENT", " more"])]
                    input += lines; expected += lines
                default:
                    let line = "SUMMARY:" + rng.word()
                    input.append(line); expected.append(line)
                }
            }
            input += ["END:VEVENT", "END:VCALENDAR"]; expected += ["END:VEVENT", "END:VCALENDAR"]
            let separator = rng.pick(["\r\n", "\n"])
            let result = DownloadsWatcher.removingAlarms(from: input.joined(separator: separator))
            guard result == expected.joined(separator: "\r\n") else { return "got \(result.debugDescription)" }
            return DownloadsWatcher.removingAlarms(from: result) == result ? nil : "not idempotent"
        }
    }
}

// MARK: - Small invariants

@MainActor
final class SmallInvariantPropertyTests: XCTestCase {
    func testRecentActionsStayBoundedAndNewestFirst() {
        Property.check("recent.bounded", runs: 50) { rng in
            let recent = RecentActions()
            var date = Date(timeIntervalSinceReferenceDate: 0)
            for index in 0..<Int.random(in: 0...250, using: &rng) {
                date = date.addingTimeInterval(1)
                recent.record("\(index)", at: date)
                if Int.random(in: 0..<100, using: &rng) == 0 { recent.clear() }
            }
            guard recent.entries.count <= RecentActions.capacity else { return "\(recent.entries.count) entries" }
            return zip(recent.entries, recent.entries.dropFirst()).allSatisfy { $0.date > $1.date } ? nil : "not newest first"
        }
    }

    func testShortcutCollisionIsAnEquivalenceOnPhysicalKeys() {
        Property.check("shortcut.equivalence") { rng in
            let make = { (rng: inout SeededGenerator) in
                Shortcut(keyCode: UInt32(rng.pick([0, 1, 44, 45])), modifiers: UInt32(rng.pick([0, 256, 2048, 6912])), key: rng.pick(["/", "N", "n", "?"]))
            }
            let a = make(&rng), b = make(&rng), c = make(&rng)
            guard a.usesSameKeys(as: a), a.usesSameKeys(as: b) == b.usesSameKeys(as: a) else { return "not reflexive/symmetric" }
            if a.usesSameKeys(as: b), b.usesSameKeys(as: c), !a.usesSameKeys(as: c) { return "not transitive" }
            let relabeled = Shortcut(keyCode: a.keyCode, modifiers: a.modifiers, key: a.key + "x")
            return a.usesSameKeys(as: relabeled) ? nil : "depends on the display label"
        }
    }

    /// Automatic features added after the first release are opt-in (AGENTS.md); listed
    /// explicitly so a changed default cannot pass by changing its own oracle.
    private let optIn: Set<Tweak> = [.windowLayouts, .deviceVolumeLimits, .safeEjectHotKey, .duplicateDownloads, .copyScreenshots, .preferEthernetForVPN,
                                     .vpnReconnectReminder, .menuBarBattery, .menuBarWiFi, .menuBarRefresh, .menuBarCutdown,
                                     .menuBarTimeMachine, .menuBarMonitor, .menuBarDisplays]

    func testDefaultEnablementFollowsStoredValuesThenTheTweakDefault() {
        Property.check("settings.defaults", runs: 100) { rng in
            let domain = "TweaksDefaultsProperty-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: domain)!
            defer { defaults.removePersistentDomain(forName: domain) }
            defaults.set([String](), forKey: TweakSettings.shareURLsKey)
            var stored: [Tweak: Bool] = [:]
            for tweak in Tweak.allCases where tweak != .autoConnectShares && rng.pick([false, false, true]) {
                stored[tweak] = rng.bool()
                defaults.set(stored[tweak], forKey: tweak.rawValue)
            }
            let settings = TweakSettings(defaults: defaults)
            for tweak in Tweak.allCases where tweak != .autoConnectShares {
                if settings.isOn(tweak) != (stored[tweak] ?? !optIn.contains(tweak)) { return "\(tweak) stored=\(String(describing: stored[tweak]))" }
            }
            return nil
        }
    }

    func testRenderPrefilterIsASupersetOfEveryMatcher() {
        let fragments = ["/Applications", "/Adobe After Effects 2026", "/Adobe After Effects 2026.app", "/Contents/MacOS", "/aerender",
                         "/aerendercore", "/Adobe Media Encoder 2026", "/Adobe Premiere Pro 2026", "/Adobe After Effects Render Engine",
                         "/Helper", ".app/", "/Library", "/adobe", "/Aerender", "/Safari"]
        Property.check("render.prefilter", runs: 2000) { rng in
            let path = (0..<Int.random(in: 1...5, using: &rng)).map { _ in rng.pick(fragments) }.joined()
            let matched = CPUSampler.shouldMeasure(path)
            let prefilter = path.withCString { CPUSampler.mightBeRenderer($0) }
            return matched && !prefilter ? "prefilter drops \(path)" : nil
        }
    }
}

// MARK: - Share recovery and processes

final class ShareAndProcessPropertyTests: XCTestCase {
    private let main = ["objc_sync_enter", "_os_unfair_lock_lock_slow", "__ulock_wait2"]
    private let stuck = ["netfs_Mount", "SMB_Mount", "GetNetworkAccountSID", "LsarGetUserName",
                         "rpc__cn_call_transceive", "rpc__cn_assoc_receive_frag", "__psynch_cvwait"]

    private func thread(_ number: Int, main: Bool, frames: [String]) -> String {
        (["    10 Thread_\(number)" + (main ? " DispatchQueue_1: com.apple.main-thread (serial)" : "")]
            + frames.map { "      10 \($0)" }).joined(separator: "\n")
    }

    /// e835daf: several retries each add a stuck mount thread; only some show LsarGetUserName.
    func testKnownHangMatchesItsModel() {
        Property.check("share.knownHang", runs: 300) { rng in
            var threads: [String] = []
            var number = 1
            let mains = rng.pick([0, 1, 1, 1, 2])
            let mainBlocked = rng.pick([true, true, false])
            for _ in 0..<mains {
                threads.append(thread(number, main: true, frames: mainBlocked ? main : ["mach_msg2_trap"])); number += 1
            }
            let mountCount = rng.pick([0, 1, 2, 3, 8, 9])
            var allStuck = true
            for _ in 0..<mountCount {
                var frames = stuck
                if rng.bool() { frames.removeAll { $0 == "LsarGetUserName" } }
                if Int.random(in: 0..<6, using: &rng) == 0 {
                    // Drop one frame of the ordered stuck stack (never netfs_Mount itself).
                    let droppable = frames.indices.dropFirst().filter { frames[$0] != "LsarGetUserName" }
                    frames.remove(at: rng.pick(Array(droppable))); allStuck = false
                }
                threads.append(thread(number, main: false, frames: frames)); number += 1
            }
            for _ in 0..<Int.random(in: 0...3, using: &rng) {
                threads.append(thread(number, main: false, frames: ["start_wqthread", "_pthread_wqthread"])); number += 1
            }
            threads.shuffle(using: &rng)
            let sample = "Call graph:\n" + threads.joined(separator: "\n")
            let lookup = threads.contains { thread in
                thread.contains("netfs_Mount") && ["GetNetworkAccountSID", "LsarGetUserName", "rpc__cn_call_transceive"].allSatisfy(thread.contains)
            }
            let expected = mains == 1 && mainBlocked && (1...8).contains(mountCount) && allStuck && lookup
            return ShareHelperRecovery.knownHang(sample) == expected ? nil : "expected \(expected) for\n\(sample)"
        }
    }

    /// 7fe08ec: the bounded runner must drain output concurrently across pipe-buffer sizes.
    func testBoundedProcessRunnerReturnsEveryByteAtPipeBoundaries() {
        Property.check("process.output", runs: 12) { rng in
            let size = rng.pick([1, 2, 65_535, 65_536, 65_537, 1 << 20, (1 << 20) + 1, Int.random(in: 1...3_000_000, using: &rng)])  // BSD head rejects -c 0
            guard let result = FileWork.runProcess("/usr/bin/head", ["-c", String(size), "/dev/zero"], timeout: 20) else {
                return "nil result for \(size) bytes"
            }
            return result.status == 0 && result.output.count == size ? nil : "status \(result.status), \(result.output.count) of \(size) bytes"
        }
    }
}
