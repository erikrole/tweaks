import Foundation
import Testing
@testable import FinderUtilitiesKit

private struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Suite struct ScopeRootsPropertyTests {
    /// Counterexample before the fix: the mount point "/Volumes//" added /Volumes itself.
    @Test func rootsAreSortedUniqueAndOnlyVolumeOrCloudFolders() {
        var rng = SplitMix(state: 0x5C0_9E)
        let home = "/Users/test"
        let mounts = ["/", "/Volumes", "/Volumes/", "/Volumes//", "/Volumes/A", "/Volumes/A/", "/Volumes/B C", "/System/Volumes/Data",
                      "/private/var/vm", "/Volumes/A//", "/dev"]
        for run in 0..<1_000 {
            let mountPoints = (0..<Int.random(in: 0...6, using: &rng)).map { _ in mounts.randomElement(using: &rng)! }
            let cloud = (0..<Int.random(in: 0...3, using: &rng)).map { _ in ["GoogleDrive-a", ".hidden", "Dropbox", "OneDrive"].randomElement(using: &rng)! }
            let roots = ScopeRoots.compute(mountPoints: mountPoints, cloudStorageEntries: cloud, home: home)
            #expect(roots == Array(Set(roots)).sorted(), "run \(run)")
            #expect(roots.contains("/"))
            for root in roots where root != "/" {
                let volume = root.hasPrefix("/Volumes/") && root.count > 9 && !root.hasSuffix("/")
                let cloudRoot = root.hasPrefix(home + "/Library/CloudStorage/") || root == home + "/Library/Mobile Documents"
                #expect(volume || cloudRoot, "run \(run): \(mountPoints) gave \(root)")
            }
            #expect(!ScopeRoots.hasChanged(old: roots, new: roots.shuffled(using: &rng)))
        }
    }
}
