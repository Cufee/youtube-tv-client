import Foundation
import XCTest
@testable import YouTubeTV

@MainActor
final class MemberVideoAccessTests: XCTestCase {
    private actor Checker {
        private var answer: CheckedContinuation<Bool, Error>?
        private(set) var calls: [String] = []

        func check(_ videoID: String, _ accountID: String) async throws -> Bool {
            calls.append("\(accountID)/\(videoID)")
            return try await withCheckedThrowingContinuation { answer = $0 }
        }

        func finish(_ result: Result<Bool, Error>) {
            answer?.resume(with: result)
            answer = nil
        }
    }

    private func waitForCalls(_ expected: [String], to client: Checker) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while await client.calls.count < expected.count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let calls = await client.calls
        XCTAssertEqual(calls, expected)
    }

    func testUnknownCardsStayHiddenAndOnlyOneCheckRunsWithoutAQueue() async throws {
        let client = Checker()
        let access = MemberVideoAccess(interval: .milliseconds(100))
        XCTAssertFalse(access.allows("one", accountID: "a", check: client.check))
        access.reset(viewer: "a")
        for _ in 0..<5 {
            for id in ["one", "two", "three"] {
                XCTAssertFalse(access.allows(id, accountID: "a", check: client.check))
            }
        }
        try await waitForCalls(["a/one"], to: client)
        await client.finish(.success(true))
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertTrue(access.allows("one", accountID: "a", check: client.check))
        try await waitForCalls(["a/one"], to: client)
        XCTAssertFalse(access.allows("two", accountID: "a", check: client.check))
        try await waitForCalls(["a/one", "a/two"], to: client)
        await client.finish(.failure(URLError(.timedOut)))
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertFalse(access.allows("two", accountID: "a", check: client.check))
        XCTAssertFalse(access.allows("three", accountID: "a", check: client.check))
        try await waitForCalls(["a/one", "a/two"], to: client)
        try await waitForCalls(["a/one", "a/two", "a/three"], to: client)
        await client.finish(.success(false))
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertFalse(access.allows("three", accountID: "a", check: client.check))
        XCTAssertTrue(access.allows("one", accountID: "a", check: client.check))
    }

    func testLateAllowanceCannotCrossAccountChangesOrOverrideSignedListing() async throws {
        let client = Checker()
        let access = MemberVideoAccess(interval: .zero)
        access.reset(viewer: "a")
        XCTAssertFalse(access.allows("one", accountID: "a", check: client.check))
        try await waitForCalls(["a/one"], to: client)
        access.reset(viewer: "b")
        access.record(true, videoID: "one", accountID: "a")
        XCTAssertFalse(access.allows("one", accountID: "a", check: client.check))
        access.reset(viewer: "a")
        await client.finish(.success(true))
        try await Task.sleep(for: .milliseconds(15))
        XCTAssertFalse(access.allows("one", accountID: "a", check: client.check))
        try await waitForCalls(["a/one", "a/one"], to: client)
        access.record(false, videoID: "one", accountID: "a")
        await client.finish(.success(true))
        try await Task.sleep(for: .milliseconds(15))
        XCTAssertFalse(access.allows("one", accountID: "a", check: client.check))
        access.record(true, videoID: "two", accountID: "a")
        XCTAssertTrue(access.allows("two", accountID: "a", check: client.check))
        access.reset(viewer: nil)
        XCTAssertFalse(access.allows("two", accountID: "a", check: client.check))
        try await waitForCalls(["a/one", "a/one"], to: client)
    }
}
