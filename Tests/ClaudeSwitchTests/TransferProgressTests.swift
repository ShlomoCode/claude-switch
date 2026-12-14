import SwiftUI
import XCTest
@testable import ClaudeSwitch

final class TransferProgressTests: XCTestCase {
    func testRapidCountsAreSampledButNewPhasesAppearImmediately() {
        var sampler = TransferProgressSampler()
        let start = ContinuousClock.now
        let total = 29_452
        for index in 0..<200 {
            let progress = History.Progress(phase: .backingUp, completed: index * 64, total: total)
            XCTAssertEqual(sampler.shouldPublish(progress, at: start.advanced(by: .milliseconds(index * 5))),
                           index.isMultiple(of: 40))
        }
        let next = History.Progress(phase: .updatingRecords, completed: 0, total: 3_000)
        XCTAssertTrue(sampler.shouldPublish(next, at: start.advanced(by: .milliseconds(996))))
    }

    @MainActor
    func testCounterWidthStaysFixedWhenCountsGainDigits() {
        func measure(completed: Int, total: Int) -> CGSize {
            let progress = History.Progress(phase: .updatingRecords, completed: completed, total: total)
            let view = NSHostingView(rootView: TransferProgressLabel(progress: progress)
                .environment(\.layoutDirection, .rightToLeft).fixedSize())
            return view.fittingSize
        }
        let first = measure(completed: 64, total: 29_452)
        XCTAssertGreaterThan(first.height, 0)
        XCTAssertEqual(first, measure(completed: 1_024, total: 29_452))
        XCTAssertEqual(first, measure(completed: 21_888, total: 29_452))
        XCTAssertEqual(first.height, measure(completed: 0, total: 0).height)
    }
}
