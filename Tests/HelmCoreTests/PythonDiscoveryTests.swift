import Foundation
@testable import HelmCore
import Testing

struct PythonDiscoveryTests {
    private static let passing = """
    import unittest

    class Case(unittest.TestCase):
        def test_pass(self):
            self.assertTrue(True)
    """

    private static let failing = """
    import unittest

    class Case(unittest.TestCase):
        def test_fail(self):
            self.fail("boom")
    """

    private func checkout(_ files: [String: String] = [:], directories: [String] = []) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PythonDiscovery_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for directory in directories {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(directory),
                withIntermediateDirectories: true)
        }
        for (path, contents) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try contents.write(to: url, atomically: true, encoding: .utf8)
        }
        return root
    }

    private func occurrences(of needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    @Test func scopesAddOneTestsPassOnlyWhenItIsNotAPackage() throws {
        let plain = try checkout(directories: ["tests"])
        defer { try? FileManager.default.removeItem(at: plain) }
        #expect(DeliveryCheck.python.scopes(in: plain) == ["python3 -B -m unittest discover",
                                                           "python3 -B -m unittest discover -s tests -t tests"])
        let packaged = try checkout(["tests/test_plain.py": Self.passing, "tests/__init__.py": ""])
        defer { try? FileManager.default.removeItem(at: packaged) }
        #expect(DeliveryCheck.python.scopes(in: packaged) == ["python3 -B -m unittest discover"])
        let absent = try checkout(["test_root.py": Self.passing])
        defer { try? FileManager.default.removeItem(at: absent) }
        #expect(DeliveryCheck.python.scopes(in: absent) == ["python3 -B -m unittest discover"])
        #expect(DeliveryCheck.swift.scopes(in: absent) == ["swift test"])
        #expect(DeliveryCheck.npm.scopes(in: absent) == ["npm test"])
    }

    @Test func countsComeFromTheWholeOutputAndTheLastSummary() {
        let truncated = "Ran 0 tests in 0.000s\n" + String(repeating: "x", count: 5_000)
        #expect(DeliveryCheck.testCount(in: truncated) == 0)
        #expect(DeliveryCheck.testCount(in: "Ran 12 tests in 0.104s\n") == 12)
        #expect(DeliveryCheck.testCount(in: "Ran 1 test in 0.001s\n") == 1)
        #expect(DeliveryCheck.testCount(in: "Ran 0 tests in 0.000s\nRan 4 tests in 0.010s\n") == 4)
        #expect(DeliveryCheck.testCount(in: "OK\n\nFAILED (failures=1)\n") == nil)
    }

    @Test func rootFailureBlocksEvenWhenPlainTestsPass() async throws {
        let root = try checkout(["test_root.py": Self.failing, "tests/test_ok.py": Self.passing])
        defer { try? FileManager.default.removeItem(at: root) }
        let (receipt, stop) = try await DeliveryCheck.python.verify(in: root, timeout: 120)
        #expect(receipt.contains("Ran 1 test in"))
        #expect(receipt.contains("-s tests -t tests exited 0"))
        switch try #require(stop) {
        case .retryableError(_, _, let message):
            #expect(message.contains("exited 1"))
            #expect(message.contains("FAILED (failures=1)"))
        default:
            Issue.record("A failing root test must block the attempt")
        }
    }

    @Test func rootFailureWithoutASummaryStillBlocksTheAttempt() async throws {
        let root = try checkout(["test_exit.py": "import os\nos._exit(1)\n"])
        defer { try? FileManager.default.removeItem(at: root) }
        let (receipt, stop) = try await DeliveryCheck.python.verify(in: root, timeout: 120)
        #expect(receipt.contains("python3 -B -m unittest discover exited 1"))
        switch try #require(stop) {
        case .retryableError(_, _, let message):
            #expect(message.hasPrefix("python3 -B -m unittest discover exited 1"))
        default:
            Issue.record("A non-zero exit must fail, never be reported as missing tests")
        }
    }

    @Test func plainTestsDirectoryRunsWithTheRootScope() async throws {
        let root = try checkout(["test_root.py": Self.passing, "tests/test_plain.py": Self.passing])
        defer { try? FileManager.default.removeItem(at: root) }
        let (receipt, stop) = try await DeliveryCheck.python.verify(in: root, timeout: 120)
        #expect(stop == nil)
        #expect(occurrences(of: "exited 0 · ran 1 tests", in: receipt) == 2)
        #expect(receipt.contains("python3 -B -m unittest discover -s tests -t tests exited 0"))
    }

    @Test func failingPlainTestsDirectoryBlocksEvenWhenTheRootPasses() async throws {
        let root = try checkout(["test_root.py": Self.passing, "tests/test_plain.py": Self.failing])
        defer { try? FileManager.default.removeItem(at: root) }
        let (receipt, stop) = try await DeliveryCheck.python.verify(in: root, timeout: 120)
        switch try #require(stop) {
        case .retryableError(_, _, let message):
            #expect(message.hasPrefix("python3 -B -m unittest discover -s tests -t tests exited 1"))
        default:
            Issue.record("A failing tests/ test must block the attempt")
        }
        #expect(receipt.contains("exited 0 · ran 1 tests"))
    }

    @Test func packagedTestsAndDuplicateBasenamesRunExactlyOnce() async throws {
        let packaged = try checkout(["test_x.py": Self.passing, "tests/__init__.py": "", "tests/test_x.py": Self.passing])
        defer { try? FileManager.default.removeItem(at: packaged) }
        let (packagedReceipt, packagedStop) = try await DeliveryCheck.python.verify(in: packaged, timeout: 120)
        #expect(packagedStop == nil)
        #expect(occurrences(of: "exited 0", in: packagedReceipt) == 1)
        #expect(packagedReceipt.contains("ran 2 tests"))

        let plain = try checkout(["test_x.py": Self.passing, "tests/test_x.py": Self.passing])
        defer { try? FileManager.default.removeItem(at: plain) }
        let (plainReceipt, plainStop) = try await DeliveryCheck.python.verify(in: plain, timeout: 120)
        #expect(plainStop == nil)
        #expect(occurrences(of: "exited 0 · ran 1 tests", in: plainReceipt) == 2)
    }

    @Test func nestedPackagesInsidePlainTestsRunExactlyOnce() async throws {
        let root = try checkout(["tests/sub/__init__.py": "", "tests/sub/test_nested.py": Self.passing,
                                 "tests/test_plain.py": Self.passing])
        defer { try? FileManager.default.removeItem(at: root) }
        let (receipt, stop) = try await DeliveryCheck.python.verify(in: root, timeout: 120)
        #expect(stop == nil)
        #expect(occurrences(of: "exited 0 · ran 2 tests", in: receipt) == 1)
    }

    @Test func emptyDiscoveryHoldsInsteadOfPassing() async throws {
        let empty = try checkout(directories: ["tests"])
        defer { try? FileManager.default.removeItem(at: empty) }
        let (_, stop) = try await DeliveryCheck.python.verify(in: empty, timeout: 120)
        switch try #require(stop) {
        case .hold(_, _, _, let summary, _):
            #expect(summary.contains("No Python tests discovered by python3 -B -m unittest discover"))
        default:
            Issue.record("An empty suite must hold, never pass")
        }
    }

    @Test func aTestsDirectoryWithoutPythonTestsDoesNotFailAPassingRoot() async throws {
        let root = try checkout(["test_root.py": Self.passing, "tests/fixtures/data.json": "{}"])
        defer { try? FileManager.default.removeItem(at: root) }
        let (receipt, stop) = try await DeliveryCheck.python.verify(in: root, timeout: 120)
        #expect(stop == nil)
        #expect(receipt.contains("exited 0 · ran 1 tests"))
        #expect(occurrences(of: "-s tests -t tests exited", in: receipt) == 1)
    }
}
