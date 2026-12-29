import XCTest
@testable import Zap

final class AppInstanceLockTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("ZapTests.Instance.\(UUID().uuidString)", isDirectory: true)

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    func testSecondLaunchIsRejectedUntilOwnerExitsAndTheFileCanBeReused() throws {
        for _ in 0..<3 {
            let instance = try XCTUnwrap(AppInstanceLock.acquire(in: directory))
            try withExtendedLifetime(instance) {
                XCTAssertNil(try AppInstanceLock.acquire(in: directory))
            }
        }
    }

    func testConcurrentFirstLaunchesHaveOneOwner() async throws {
        let folder = directory
        let owners = try await withThrowingTaskGroup(of: AppInstanceLock?.self) { group in
            for _ in 0..<10 {
                group.addTask { try AppInstanceLock.acquire(in: folder) }
            }
            // Hold every successful acquisition until all ten launches finish.
            var acquired: [AppInstanceLock] = []
            for try await owner in group {
                if let owner { acquired.append(owner) }
            }
            return acquired
        }
        XCTAssertEqual(owners.count, 1)
    }

    func testSpotlightLockIsIndependent() throws {
        let instance = try XCTUnwrap(AppInstanceLock.acquire(in: directory))
        defer { withExtendedLifetime(instance) {} }
        let fd = open(directory.appendingPathComponent("Spotlight.lock").path,
                      O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        guard fd >= 0 else { return }
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        XCTAssertNil(try AppInstanceLock.acquire(in: directory))
    }

    func testLockDoesNotFollowASymlinkOrTreatAnIOErrorAsAnotherInstance() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent("Unrelated")
        try FileManager.default.createSymbolicLink(
            at: directory.appendingPathComponent("Main.lock"), withDestinationURL: target
        )
        XCTAssertThrowsError(try AppInstanceLock.acquire(in: directory))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }
}
