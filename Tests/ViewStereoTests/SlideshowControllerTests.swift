import AppKit
import XCTest
@testable import ViewStereo

final class SlideshowControllerTests: XCTestCase {
    private func makeItem(name: String, ext: String = "jpg") -> StereoBatchItem {
        let url = URL(fileURLWithPath: "/tmp/\(name).\(ext)")
        return StereoBatchItem(
            baseName: name,
            displayLabel: "\(name).\(ext)",
            leftURL: url,
            rightURL: nil
        )
    }

    func testBuildSlidesFiltersVideosAndPreservesActiveIndex() {
        let items = [
            makeItem(name: "card_01", ext: "jpg"),
            makeItem(name: "clip_02", ext: "mp4"),
            makeItem(name: "card_03", ext: "png"),
            makeItem(name: "card_04", ext: "tif")
        ]
        let activeID = items[2].id

        let built = SlideshowQueueBuilder.buildSlides(
            from: items,
            activeItemID: activeID,
            shuffle: false
        )

        XCTAssertEqual(built.slides.count, 3)
        XCTAssertEqual(built.startIndex, 1)
        XCTAssertEqual(built.slides[built.startIndex].batchItemID, activeID)
        XCTAssertFalse(built.slides.contains(where: { $0.displayName.hasSuffix(".mp4") }))
    }

    func testBuildSlidesShuffleKeepsActiveSlideFirst() {
        let items = (1...10).map { makeItem(name: String(format: "card_%02d", $0)) }
        let activeID = items[4].id

        let built = SlideshowQueueBuilder.buildSlides(
            from: items,
            activeItemID: activeID,
            shuffle: true,
            randomSeed: 42
        )

        XCTAssertEqual(built.slides.count, 10)
        XCTAssertEqual(built.startIndex, 0)
        XCTAssertEqual(built.slides.first?.batchItemID, activeID)
        XCTAssertEqual(Set(built.slides.map(\.id)).count, 10)
    }

    func testNextIndexLoopingAndNonLooping() {
        XCTAssertEqual(SlideshowQueueBuilder.nextIndex(current: 2, delta: 1, count: 3, isLooping: true), 0)
        XCTAssertEqual(SlideshowQueueBuilder.nextIndex(current: 0, delta: -1, count: 3, isLooping: true), 2)
        XCTAssertNil(SlideshowQueueBuilder.nextIndex(current: 2, delta: 1, count: 3, isLooping: false))
        XCTAssertNil(SlideshowQueueBuilder.nextIndex(current: 0, delta: -1, count: 3, isLooping: false))
        XCTAssertEqual(SlideshowQueueBuilder.nextIndex(current: 1, delta: 1, count: 3, isLooping: false), 2)
    }

    func testPrefetchIndicesRespectsLoopAndBounds() {
        XCTAssertEqual(SlideshowQueueBuilder.prefetchIndices(current: 3, count: 5, isLooping: true, maxAhead: 2), [4, 0])
        XCTAssertEqual(SlideshowQueueBuilder.prefetchIndices(current: 3, count: 5, isLooping: false, maxAhead: 2), [4])
        XCTAssertEqual(SlideshowQueueBuilder.prefetchIndices(current: 0, count: 2, isLooping: true, maxAhead: 2), [1])
        XCTAssertEqual(SlideshowQueueBuilder.prefetchIndices(current: 0, count: 1, isLooping: true, maxAhead: 2), [])
    }

    func testComposePhysicalPolarizedInterlacesEvenAndOddRows() {
        let w = 4
        let h = 4
        // 左=純赤 (255,0,0)、右=純青 (0,0,255)
        var left = [UInt8](repeating: 0, count: w * h * 3)
        var right = [UInt8](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) {
            left[i * 3] = 255
            right[i * 3 + 2] = 255
        }

        guard let img = SlideshowImageComposer.composePhysicalPolarized(
            leftRGB: left,
            rightRGB: right,
            width: w,
            height: h,
            targetPixelWidth: 4,
            targetPixelHeight: 4,
            backingScaleFactor: 2.0,
            isSwapped: false
        ),
        let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil),
        let data = cg.dataProvider?.data as Data? else {
            XCTFail("Failed to compose polarized image")
            return
        }

        XCTAssertEqual(cg.width, 4)
        XCTAssertEqual(cg.height, 4)
        XCTAssertEqual(img.size.width, 2.0, accuracy: 0.01)
        XCTAssertEqual(img.size.height, 2.0, accuracy: 0.01)

        // y=0 (偶数行) は左眼（赤）
        XCTAssertEqual(data[0], 255)
        XCTAssertEqual(data[2], 0)
        // y=1 (奇数行) は右眼（青）
        let row1Offset = cg.bytesPerRow
        XCTAssertEqual(data[row1Offset], 0)
        XCTAssertEqual(data[row1Offset + 2], 255)
    }

    func testComposeScreenSBSFullAndHalfLayouts() {
        let w = 8
        let h = 4
        var left = [UInt8](repeating: 0, count: w * h * 3)
        var right = [UInt8](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) {
            left[i * 3] = 220
            right[i * 3 + 1] = 200
        }

        let fullImg = SlideshowImageComposer.composeScreenSBS(
            leftRGB: left,
            rightRGB: right,
            width: w,
            height: h,
            targetPixelWidth: 160,
            targetPixelHeight: 80,
            backingScaleFactor: 2.0,
            layout: .fullSBS,
            isSwapped: false
        )
        XCTAssertNotNil(fullImg)
        XCTAssertEqual(fullImg?.size.width ?? 0, 80.0, accuracy: 0.01)
        XCTAssertEqual(fullImg?.size.height ?? 0, 40.0, accuracy: 0.01)

        let halfImg = SlideshowImageComposer.composeScreenSBS(
            leftRGB: left,
            rightRGB: right,
            width: w,
            height: h,
            targetPixelWidth: 160,
            targetPixelHeight: 80,
            backingScaleFactor: 1.0,
            layout: .halfSBS,
            isSwapped: false
        )
        XCTAssertNotNil(halfImg)
        XCTAssertEqual(halfImg?.size.width ?? 0, 160.0, accuracy: 0.01)
        XCTAssertEqual(halfImg?.size.height ?? 0, 80.0, accuracy: 0.01)
    }
}
