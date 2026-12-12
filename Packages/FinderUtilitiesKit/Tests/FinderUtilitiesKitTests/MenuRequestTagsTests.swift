import Foundation
import Testing
@testable import FinderUtilitiesKit

/// Review finding 41: Copy Path / Copy Original Path keep the selection the menu was
/// built for, through the same bounded tag store as image and Overcast actions.
struct MenuRequestTagsTests {
    @Test func aLaterMenuCannotChangeAnEarlierMenusSelection() {
        var tags = MenuRequestTags<[URL]>()
        let first = [URL(fileURLWithPath: "/Volumes/users/shares/Media/A.mov")]
        let firstTag = tags.remember(first)
        let secondTag = tags.remember([])  // e.g. a container menu with nothing selected
        #expect(firstTag != secondTag)
        #expect(tags.value(for: firstTag) == first)
        #expect(tags.value(for: secondTag) == [])
        #expect(tags.value(for: 0) == nil)
    }

    @Test func storeIsBoundedAndForgetsTheOldestFirst() {
        var tags = MenuRequestTags<Int>(capacity: 3)
        let issued = (0..<5).map { tags.remember($0) }
        #expect(tags.count == 3)
        #expect(tags.value(for: issued[0]) == nil)
        #expect(tags.value(for: issued[1]) == nil)
        #expect(issued[2...].map { tags.value(for: $0) } == [2, 3, 4])
    }

    @Test func wrapsBeforeOverflowWithoutReusingALiveTag() {
        var tags = MenuRequestTags<String>(capacity: 4, startingAt: Int.max - 1)
        let last = tags.remember("before")
        #expect(last == Int.max - 1)
        let wrapped = tags.remember("after")
        #expect(wrapped == MenuRequestTags<String>.firstTag)
        #expect(tags.value(for: wrapped) == "after")
        #expect(tags.value(for: last) == nil)
    }
}
