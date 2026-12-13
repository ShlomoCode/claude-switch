import Darwin
import Foundation
import XCTest
@testable import ClaudeSwitch

final class WorkflowTests: XCTestCase {
    func testProfileStoreRejectsCaseVariantsOfTheSameProfileID() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }

        let id = "0A000000-0000-0000-0000-00000000000B"
        let original = try JSONEncoder().encode([
            Profile(id: id, name: "First"),
            Profile(id: id.lowercased(), name: "Same profile")
        ])
        try original.write(to: file)

        XCTAssertThrowsError(try ProfileStore.load(from: file))
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    @MainActor
    func testSlowInspectionLetsMainActorContinue() async throws {
        let started = XCTestExpectation(description: "Started inspecting in the background")
        let allowCompletion = DispatchSemaphore(value: 0)
        let inspection = Task {
            await Desktop.inspect {
                started.fulfill()
                return allowCompletion.wait(timeout: .now() + 2) == .success && !Thread.isMainThread
            }
        }

        await fulfillment(of: [started], timeout: 1)
        allowCompletion.signal()
        let ranOffMainThread = await inspection.value
        XCTAssertTrue(ranOffMainThread)
    }

    func testProcessCheckRecognizesClaudeMainAndHelperExecutables() {
        XCTAssertTrue(Desktop.isClaudeExecutable("/Applications/Claude.app/Contents/MacOS/Claude"))
        XCTAssertTrue(Desktop.isClaudeExecutable("/Applications/Claude.app/Contents/Frameworks/Claude Helper (Renderer).app/Contents/MacOS/Claude Helper (Renderer)"))
        XCTAssertTrue(Desktop.isClaudeExecutable("Claude"))
        XCTAssertFalse(Desktop.isClaudeExecutable("/bin/zsh"))
        XCTAssertFalse(Desktop.isClaudeExecutable("/Applications/Claude Switch.app/Contents/MacOS/ClaudeSwitch"))
        XCTAssertFalse(Desktop.isClaudeExecutable("/Applications/Other.app/Contents/MacOS/Claude Helper (Renderer)"))
    }

    func testUnreapedClaudeHelperDoesNotBlockTransfer() {
        var helper = kinfo_proc()
        helper.kp_proc.p_pid = .max
        withUnsafeMutableBytes(of: &helper.kp_proc.p_comm) {
            $0.copyBytes(from: "Claude Helper".utf8)
        }
        helper.kp_proc.p_stat = Int8(SRUN)
        XCTAssertTrue(Desktop.isRunningClaudeProcess(helper))
        helper.kp_proc.p_stat = Int8(SZOMB)
        XCTAssertFalse(Desktop.isRunningClaudeProcess(helper))
    }
}
