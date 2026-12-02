import XCTest
@testable import GitScopeCore
import SQLite3

final class GitScopeCoreTests: XCTestCase {
    func testCodeQualityDetectsDuplicatesAndLinksOwnership() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sample = (1...14).map { "let result\($0) = process(input\($0), options: config\($0))" }.joined(separator: "\n")
        try sample.write(to: root.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)
        try sample.write(to: root.appendingPathComponent("b.swift"), atomically: true, encoding: .utf8)
        let commit = Commit(id: "abc", author: "Ada", email: "ada@test.local", date: Date(), subject: "Test",
                            changes: [FileChange(path: "a.swift", additions: 14, deletions: 0),
                                      FileChange(path: "b.swift", additions: 14, deletions: 0)])
        let secondCommit = Commit(id: "def", author: "Ada", email: "ada@test.local", date: Date(), subject: "Another change",
                                  changes: [FileChange(path: "a.swift", additions: 1, deletions: 0),
                                            FileChange(path: "b.swift", additions: 1, deletions: 0)])
        let snapshot = RepositorySnapshot(root: root, head: "def", shallow: false,
                                          commits: [commit, secondCommit], fileSizes: ["a.swift": 300, "b.swift": 300])
        let metrics = AnalysisEngine().compute(snapshot)
        let quality = CodeQualityAnalyzer().analyze(root: root, metrics: metrics)
        XCTAssertEqual(quality.inspectedFiles, 2)
        XCTAssertFalse(quality.duplicates.isEmpty)
        XCTAssertEqual(metrics.ownership.first { $0.path == "a.swift" }?.contributors.first?.email, "ada@test.local")
    }

    func testDuplicateBlocksSkipImportsAndMergeWindows() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let shared = (1...16).map { "let calculated\($0) = performOperation(source\($0), configuration: setting\($0))" }.joined(separator: "\n")
        let first = "import Foundation\n// Header comment\n" + shared + "\n"
        let second = "import Foundation\n// Different comment\n" + shared + "\n"
        try first.write(to: root.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)
        try second.write(to: root.appendingPathComponent("b.swift"), atomically: true, encoding: .utf8)
        let commit = Commit(id: "test", author: "A", email: "a@fixture.test", date: Date(), subject: "fixture",
                            changes: [FileChange(path: "a.swift", additions: 16, deletions: 0),
                                      FileChange(path: "b.swift", additions: 16, deletions: 0)])
        let metrics = AnalysisEngine().compute(RepositorySnapshot(root: root, head: "test", shallow: false,
                                         commits: [commit], fileSizes: [:]))
        let report = CodeQualityAnalyzer().analyze(root: root, metrics: metrics)
        XCTAssertEqual(report.duplicates.count, 1)
        XCTAssertEqual(report.duplicates[0].lineCount, 16)
        XCTAssertEqual(report.duplicates[0].firstLine, 3)
        XCTAssertEqual(report.duplicates[0].firstEndLine, 18)
        XCTAssertEqual(report.duplicates[0].secondLine, 3)
        XCTAssertFalse(report.truncated)
    }

    func testOnlyImportsAndCommentsAreNotDuplicates() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let boilerplate = (1...14).map { "import Package\($0)\n// Comment \($0)" }.joined(separator: "\n")
        for file in ["a.swift", "b.swift"] {
            try boilerplate.write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        let commit = Commit(id: "test", author: "A", email: "a@fixture.test", date: Date(), subject: "fixture",
                            changes: [FileChange(path: "a.swift", additions: 14, deletions: 0),
                                      FileChange(path: "b.swift", additions: 14, deletions: 0)])
        let metrics = AnalysisEngine().compute(RepositorySnapshot(root: root, head: "test", shallow: false,
                                          commits: [commit], fileSizes: [:]))
        XCTAssertTrue(CodeQualityAnalyzer().analyze(root: root, metrics: metrics).duplicates.isEmpty)
    }

    func testCodeQualityExcludesDocumentationAndAnalyzesSingleCommitFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let oldCommit = Commit(id: "1", author: "Ada", email: "ada@test.local", date: Date(), subject: "Initial",
                               changes: [FileChange(path: "docs/USER_GUIDE.md", additions: 1000, deletions: 0),
                                         FileChange(path: "Source.swift", additions: 10, deletions: 0),
                                         FileChange(path: "Single.swift", additions: 200, deletions: 0)])
        let newCommit = Commit(id: "2", author: "Ada", email: "ada@test.local", date: Date(), subject: "Update",
                               changes: [FileChange(path: "Source.swift", additions: 4, deletions: 1)])
        let snapshot = RepositorySnapshot(root: root, head: "2", shallow: false,
                                          commits: [oldCommit, newCommit], fileSizes: [:])
        try "func single(a: Int, b: Int, c: Int, d: Int, e: Int, f: Int) {}".write(
            to: root.appendingPathComponent("Single.swift"), atomically: true, encoding: .utf8)
        let quality = CodeQualityAnalyzer().analyze(root: root, metrics: AnalysisEngine().compute(snapshot))
        XCTAssertEqual(quality.findings.map(\.path), ["Single.swift"])
        XCTAssertEqual(quality.excludedNonCodeFiles, 1)
    }

    func testCodeQualityV4ExcludesVersionedSwiftPackageManifests() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let content = (1...15).map { "let dependency\($0) = packageOption(parameter\($0), configuration\($0))" }.joined(separator: "\n")
        let paths = ["Package@swift-6.0.swift", "Package@swift-6.1.swift", "Source.swift"]
        for path in paths {
            try content.write(to: root.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }
        let commits = (1...2).map { number in
            Commit(id: "\(number)", author: "A", email: "a@test.local", date: Date(), subject: "Update",
                   changes: paths.map { FileChange(path: $0, additions: 15, deletions: 0) })
        }
        let metrics = AnalysisEngine().compute(RepositorySnapshot(root: root, head: "2", shallow: false,
                                                  commits: commits, fileSizes: [:]))
        let report = CodeQualityAnalyzer().analyze(root: root, metrics: metrics)
        XCTAssertEqual(report.inspectedFiles, 1)
        XCTAssertEqual(report.excludedNonCodeFiles, 2)
        XCTAssertTrue(report.duplicates.isEmpty)
        XCTAssertTrue(report.duplicateGroups.isEmpty)
    }

    func testCodeQualityGroupsThreeIdenticalFilesAndScopesDuplicates() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Src"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Tests"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let content = (1...18).map { "let result\($0) = calculate(value\($0), configuration: config\($0))" }.joined(separator: "\n")
        let paths = ["Src/Alpha.swift", "Src/Beta.swift", "Tests/AlphaTests.swift"]
        for path in paths {
            try content.write(to: root.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }
        let commits = (1...3).map { number in
            Commit(id: "\(number)", author: "A", email: "a@test.local", date: Date(), subject: "Update",
                   changes: paths.map { FileChange(path: $0, additions: 18, deletions: 0) })
        }
        let metrics = AnalysisEngine().compute(RepositorySnapshot(root: root, head: "3", shallow: false,
                                                  commits: commits, fileSizes: [:]))
        let report = CodeQualityAnalyzer().analyze(root: root, metrics: metrics)
        XCTAssertEqual(report.duplicates.count, 3, "Three file pairs for the same content")
        XCTAssertEqual(report.duplicateGroups.count, 1, "Unique block, not number of pairs")
        XCTAssertEqual(report.duplicateGroups[0].locations.count, 3)
        XCTAssertEqual(report.scopedDuplicateGroups(.production).count, 1)
        XCTAssertEqual(report.scopedDuplicateGroups(.production)[0].locations.count, 2)
        XCTAssertEqual(report.scopedDuplicateGroups(.tests).count, 0)
        XCTAssertEqual(report.scopedDuplicateGroups(.all).count, 1)
        XCTAssertFalse(report.truncated)
    }

    func testCodeQualityV4SeparatesTestNamePatterns() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let paths = ["App/Service.swift", "App/Contest.swift", "App/ServiceTests.swift", "src/__tests__/helper.ts", "src/cache.test.ts"]
        for path in paths {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "func example(a: Int, b: Int, c: Int, d: Int, e: Int, f: Int) {}\n".write(to: file, atomically: true, encoding: .utf8)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let commits = (1...2).map { number in
            Commit(id: "\(number)", author: "A", email: "a@test.local", date: Date(), subject: "Update",
                   changes: paths.map { FileChange(path: $0, additions: 1, deletions: 0) })
        }
        let metrics = AnalysisEngine().compute(RepositorySnapshot(root: root, head: "2", shallow: false,
                                                  commits: commits, fileSizes: [:]))
        let report = CodeQualityAnalyzer().analyze(root: root, metrics: metrics)
        XCTAssertEqual(Set(report.scopedFindings(.production).map(\.path)), Set(["App/Service.swift", "App/Contest.swift"]))
        XCTAssertEqual(Set(report.scopedFindings(.tests).map(\.path)),
                       Set(["App/ServiceTests.swift"]))
    }

    func testCodeQualityV5ReportsRealSkipReasonsAndPaths() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "let result = request.value\n".write(to: root.appendingPathComponent("valid.swift"),
                                                atomically: true, encoding: .utf8)
        try Data(repeating: 65, count: 512_001).write(to: root.appendingPathComponent("large.swift"))
        try Data([65, 0, 66]).write(to: root.appendingPathComponent("binary.swift"))
        try Data([0xFF, 0xFE]).write(to: root.appendingPathComponent("nonutf8.swift"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link.swift"),
                                                    withDestinationURL: root.appendingPathComponent("valid.swift"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("directory.swift"),
                                                withIntermediateDirectories: true)
        let paths = ["valid.swift", "large.swift", "binary.swift", "nonutf8.swift",
                     "link.swift", "directory.swift", "missing.swift", "../escape.swift"]
        let commit = Commit(id: "v5", author: "Ada", email: "ada@test.local", date: Date(),
                            subject: "History", changes: paths.map { FileChange(path: $0, additions: 1, deletions: 0) })
        let metrics = AnalysisEngine().compute(RepositorySnapshot(root: root, head: "v5", shallow: false,
                                                  commits: [commit], fileSizes: [:]))
        let report = CodeQualityAnalyzer().analyze(root: root, metrics: metrics)
        XCTAssertEqual(report.inspectedFiles, 1)
        XCTAssertEqual(report.skippedFiles, 7)
        XCTAssertEqual(report.skippedDetails.count, report.skippedFiles)
        XCTAssertEqual(report.totalCandidateSourceFiles, 8)
        XCTAssertEqual(report.notProcessedFiles, 0)
        XCTAssertEqual(report.skippedCount(for: .missing), 1)
        XCTAssertEqual(report.skippedCount(for: .tooLarge), 1)
        XCTAssertEqual(report.skippedCount(for: .binary), 2)
        XCTAssertEqual(report.skippedCount(for: .symlink), 1)
        XCTAssertEqual(report.skippedCount(for: .notRegular), 1)
        XCTAssertEqual(report.skippedCount(for: .unsafePath), 1)
        XCTAssertEqual(Set(report.skippedDetails.map(\.path)), Set(paths).subtracting(["valid.swift"]))
        XCTAssertEqual(report.attemptedCoveragePercent, 12.5, accuracy: 0.01)
    }

    func testCodeQualityV5ZeroSkippedFilesHasFullAttemptedCoverage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "let x = 123\n".write(to: root.appendingPathComponent("file.swift"),
                                       atomically: true, encoding: .utf8)
        let commit = Commit(id: "v5", author: "Ada", email: "ada@test.local", date: Date(),
                            subject: "History", changes: [FileChange(path: "file.swift", additions: 1, deletions: 0)])
        let metrics = AnalysisEngine().compute(RepositorySnapshot(root: root, head: "v5", shallow: false,
                                                  commits: [commit], fileSizes: [:]))
        let report = CodeQualityAnalyzer().analyze(root: root, metrics: metrics)
        XCTAssertEqual(report.skippedFiles, 0)
        XCTAssertEqual(report.skippedDetails.count, 0)
        XCTAssertEqual(report.inspectedFiles, 1)
        XCTAssertEqual(report.attemptedCoveragePercent, 100, accuracy: 0.01)
    }

    private let oid = String(repeating: "a", count: 40)
    private func history(_ records: String) -> Data {
        Data("\0GITSCOPEv1\0\(oid)\0Ada\0ada@example.test\01700000000\0A subject\0\n\(records)".utf8)
    }
    func testMetadataAndUnusualPaths() throws {
        let commits = try HistoryParser().parse(history("4\t2\tSources/a\tb\ncafé.swift\0"))
        XCTAssertEqual(commits.count, 1)
        XCTAssertEqual(commits[0].id, oid)
        XCTAssertEqual(commits[0].author, "Ada")
        XCTAssertEqual(commits[0].email, "ada@example.test")
        XCTAssertEqual(commits[0].date.timeIntervalSince1970, 1700000000)
        XCTAssertEqual(commits[0].changes[0].path, "Sources/a\tb\ncafé.swift")
        XCTAssertEqual(commits[0].changes[0].additions, 4)
        XCTAssertEqual(commits[0].changes[0].deletions, 2)
    }
    func testBinaryRenameAndEmptyCommit() throws {
        let parser = HistoryParser()
        let commit = try XCTUnwrap(parser.parse(history("-\t-\timage.png\00\t0\t\0old name\0new name\0")).first)
        XCTAssertTrue(commit.changes[0].isBinary)
        XCTAssertEqual(commit.changes[1].oldPath, "old name")
        XCTAssertEqual(commit.changes[1].path, "new name")
        XCTAssertEqual(try parser.parse(history("")).first?.changes.count, 0)
    }
    func testMalformedOutputFailsInsteadOfPublishingPartialMetrics() {
        XCTAssertThrowsError(try HistoryParser().parse(history("bad\t2\tfile\0")))
        XCTAssertThrowsError(try HistoryParser().parse(history("0\t0\t\0old\0")))
        XCTAssertThrowsError(try HistoryParser().parse(Data([0xff])))
        XCTAssertThrowsError(try HistoryParser().parse(Data("truncated".utf8)))
    }
    func testTreeSizeAndSubmodulePolicy() throws {
        let sizes = try HistoryParser().parseTree(Data("100644 blob \(oid)      12\twith\ttab\nname\0160000 commit \(oid)       -\tsubmodule\0".utf8))
        XCTAssertEqual(sizes, ["with\ttab\nname": 12])
    }
    func testMetricsFrequencyChurnBinaryAuthorsAndMonthGaps() {
        let a = FileChange(path: "a", additions: 3, deletions: 1)
        let b = FileChange(path: "b", additions: nil, deletions: nil)
        let commits = [
            Commit(id: "1", author: "Ada", email: "ADA@example.test", date: Date(timeIntervalSince1970: 1704067200), subject: "January", changes: [a, b]),
            Commit(id: "2", author: "Ada renamed", email: "ada@example.test", date: Date(timeIntervalSince1970: 1709251200), subject: "March", changes: [a])
        ]
        let metrics = AnalysisEngine().compute(RepositorySnapshot(root: URL(fileURLWithPath: "/tmp"), head: oid, shallow: false, commits: commits, fileSizes: ["a": 20]))
        XCTAssertEqual(metrics.commits, 2); XCTAssertEqual(metrics.authors, 1)
        XCTAssertEqual(metrics.additions, 6); XCTAssertEqual(metrics.deletions, 2)
        XCTAssertEqual(metrics.binaryChanges, 1)
        XCTAssertEqual(metrics.hotspots.map(\.path), ["a", "b"])
        XCTAssertEqual(metrics.hotspots[0].frequency, 2)
        XCTAssertEqual(metrics.hotspots[0].size, 20)
        XCTAssertNil(metrics.hotspots[1].size)
        XCTAssertEqual(metrics.activity.map(\.commits), [1, 0, 1])
    }
    func testEmptyMetricsAndDeterministicTieBreak() {
        let empty = RepositorySnapshot(root: URL(fileURLWithPath: "/tmp"), head: oid, shallow: false, commits: [], fileSizes: [:])
        XCTAssertTrue(AnalysisEngine().compute(empty).activity.isEmpty)
        let commit = Commit(id: oid, author: "A", email: "a", date: Date(), subject: "", changes: [FileChange(path: "z", additions: 1, deletions: 0), FileChange(path: "a", additions: 1, deletions: 0)])
        XCTAssertEqual(AnalysisEngine().compute(RepositorySnapshot(root: empty.root, head: oid, shallow: false, commits: [commit], fileSizes: [:])).hotspots.map(\.path), ["a", "z"])
    }
    func testRealGitReadOnlyIntegration() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ args: [String]) throws -> String {
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", root.path] + args
            process.environment = ["PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_AUTHOR_NAME": "Fixture", "GIT_AUTHOR_EMAIL": "fixture@example.test", "GIT_COMMITTER_NAME": "Fixture", "GIT_COMMITTER_EMAIL": "fixture@example.test"]
            let pipe = Pipe(); process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
            try process.run(); let data = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
        }
        _ = try git(["init", "-b", "main"])
        let name = "café\tline\nfile.txt"
        try "one\ntwo\n".write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        try Data([0, 1, 2, 3]).write(to: root.appendingPathComponent("binary.bin"))
        _ = try git(["add", "."]); _ = try git(["commit", "-m", "Initial"])
        _ = try git(["mv", name, "renamed.txt"]); _ = try git(["commit", "-m", "Rename"])
        _ = try git(["checkout", "-b", "feature"])
        try "branch\n".write(to: root.appendingPathComponent("branch.txt"), atomically: true, encoding: .utf8)
        _ = try git(["add", "."]); _ = try git(["commit", "-m", "Branch"])
        _ = try git(["checkout", "main"])
        _ = try git(["merge", "--no-ff", "feature", "-m", "Merge"])
        let marker = root.appendingPathComponent("HOOK_EXECUTED")
        let hook = root.appendingPathComponent(".git/hooks/post-checkout")
        try "#!/bin/sh\ntouch '\(marker.path)'\n".write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        let before = try git(["status", "--porcelain=v1"])
        let headBefore = try git(["rev-parse", "HEAD"])
        let snapshot = try GitRepositoryService().load(root)
        XCTAssertEqual(snapshot.commits.count, Int(try git(["rev-list", "--count", "--no-merges", "HEAD"])))
        XCTAssertEqual(snapshot.commits.count, 3)
        XCTAssertTrue(snapshot.commits.flatMap(\.changes).contains { $0.oldPath == name && $0.path == "renamed.txt" })
        XCTAssertEqual(AnalysisEngine().compute(snapshot).additions, 3)
        XCTAssertEqual(AnalysisEngine().compute(snapshot).binaryChanges, 1)
        XCTAssertEqual(snapshot.fileSizes["renamed.txt"], 8)
        XCTAssertEqual(try git(["status", "--porcelain=v1"]), before)
        XCTAssertEqual(try git(["rev-parse", "HEAD"]), headBefore)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }
    func testInvalidRepositoryReportsError() throws {
        XCTAssertThrowsError(try GitRepositoryService().load(FileManager.default.temporaryDirectory))
    }
    // v6: the selected commit's file tree is authoritative; deleted historical paths
    // and untracked working-tree files must not be treated as scan candidates.
    func testCodeQualityV6ScansOnlySelectedRevisionPaths() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ args: [String]) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", root.path] + args
            process.environment = ["PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1",
                                   "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_AUTHOR_NAME": "Tester",
                                   "GIT_AUTHOR_EMAIL": "tester@example.test", "GIT_COMMITTER_NAME": "Tester",
                                   "GIT_COMMITTER_EMAIL": "tester@example.test"]
            let pipe = Pipe(); process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, "git \(args)")
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
        }
        let repeated = (1...16).map { "let value\($0) = computeResult(input\($0), configuration: option\($0))" }.joined(separator: "\n") + "\n"
        _ = try git(["init", "-b", "main"])
        try "old history\n".write(to: root.appendingPathComponent("old.swift"), atomically: true, encoding: .utf8)
        try repeated.write(to: root.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)
        try repeated.write(to: root.appendingPathComponent("b.swift"), atomically: true, encoding: .utf8)
        _ = try git(["add", "."]); _ = try git(["commit", "-m", "Initial"])
        let initial = try git(["rev-parse", "HEAD"])
        _ = try git(["rm", "old.swift"])
        _ = try git(["commit", "-m", "Remove legacy file"])
        let selected = try git(["rev-parse", "HEAD"])
        try repeated.write(to: root.appendingPathComponent("untracked.swift"), atomically: true, encoding: .utf8)
        let commit1 = Commit(id: initial, author: "Tester", email: "tester@example.test", date: Date(),
                             subject: "Initial", changes: ["old.swift", "a.swift", "b.swift"].map {
                                 FileChange(path: $0, additions: 16, deletions: 0) })
        let commit2 = Commit(id: selected, author: "Tester", email: "tester@example.test", date: Date(),
                             subject: "Removal", changes: [FileChange(path: "old.swift", additions: 0, deletions: 1)])
        let snapshot = RepositorySnapshot(root: root, head: selected, shallow: false,
                                          commits: [commit1, commit2],
                                          fileSizes: ["a.swift": repeated.utf8.count, "b.swift": repeated.utf8.count])
        let result = CodeQualityAnalyzer().analyze(snapshot: snapshot, metrics: AnalysisEngine().compute(snapshot))
        XCTAssertTrue(result.revisionBasedScan)
        XCTAssertEqual(result.inspectedFiles, 2)
        XCTAssertEqual(result.skippedFiles, 0)
        XCTAssertEqual(result.historicalOnlyPaths, 1)
        XCTAssertEqual(result.totalCandidateSourceFiles, 2)
        XCTAssertEqual(result.attemptedCoveragePercent, 100)
        XCTAssertEqual(result.duplicateGroups.count, 1)
        XCTAssertEqual(Set(result.duplicateGroups[0].locations.map(\.path)), ["a.swift", "b.swift"])
        XCTAssertFalse(result.duplicateGroups[0].locations.contains { $0.path == "untracked.swift" })
    }

    func testCodeQualityV6ReadsOldBranchBlobWithoutCheckout() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ args: [String]) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", root.path] + args
            process.environment = ["PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1",
                                   "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_AUTHOR_NAME": "Tester",
                                   "GIT_AUTHOR_EMAIL": "tester@example.test", "GIT_COMMITTER_NAME": "Tester",
                                   "GIT_COMMITTER_EMAIL": "tester@example.test"]
            let pipe = Pipe(); process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, "git \(args)")
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
        }
        _ = try git(["init", "-b", "main"])
        let repeated = (1...16).map { "let result\($0) = calculate(input\($0), config: value\($0))" }.joined(separator: "\n") + "\n"
        try repeated.write(to: root.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)
        let originalB = repeated + "func old(a: Int, b: Int, c: Int, d: Int, e: Int, f: Int) {}\npublic struct Settings { public static var flag = 0 }\n"
        try originalB.write(to: root.appendingPathComponent("b.swift"), atomically: true, encoding: .utf8)
        _ = try git(["add", "."]); _ = try git(["commit", "-m", "Identical at this revision"])
        let oldSHA = try git(["rev-parse", "HEAD"])
        try "let latest = \"different code here\"\n".write(to: root.appendingPathComponent("b.swift"), atomically: true, encoding: .utf8)
        _ = try git(["add", "."]); _ = try git(["commit", "-m", "Modify working tree"])
        let newSHA = try git(["rev-parse", "HEAD"])
        let changes = ["a.swift", "b.swift"].map { FileChange(path: $0, additions: 16, deletions: 0) }
        let oldCommit = Commit(id: oldSHA, author: "Tester", email: "tester@example.test", date: Date(), subject: "Old", changes: changes)
        let snapshot = RepositorySnapshot(root: root, head: oldSHA, shallow: false,
                                          commits: [oldCommit], fileSizes: ["a.swift": repeated.utf8.count,
                                                                             "b.swift": originalB.utf8.count])
        let report = CodeQualityAnalyzer().analyze(snapshot: snapshot, metrics: AnalysisEngine().compute(snapshot))
        XCTAssertEqual(report.inspectedFiles, 2)
        XCTAssertEqual(report.duplicateGroups.count, 1, "The selected historical SHA has duplicate code even though the current checkout does not")
        XCTAssertEqual(try git(["rev-parse", "HEAD"]), newSHA, "Scanning must not checkout or change HEAD")
        XCTAssertEqual(try git(["status", "--porcelain"]), "", "Scanning must not modify the working tree")
        XCTAssertEqual(report.scopedComplexityFindings(.all).map(\.path), ["b.swift"])
        XCTAssertEqual(report.findings.first?.startLine, 17)
        XCTAssertEqual(report.findings.first?.rule, .parameterCount)

        let database = root.appendingPathComponent(".git/quality.sqlite")
        let service = CodeQualityCacheService(cacheURL: database)
        let metrics = AnalysisEngine().compute(snapshot)
        XCTAssertEqual(service.loadOrCompute(snapshot: snapshot, metrics: metrics).status, .stored)
        let design = try XCTUnwrap(report.scopedDesignFindings(.all).first)
        let key = try XCTUnwrap(FindingReviewKey(root: root, revision: oldSHA, finding: design))
        try service.cache.saveReview(FindingReview(key: key, finding: design, status: .acceptable))
        let cached = service.loadOrCompute(snapshot: snapshot, metrics: metrics)
        XCTAssertEqual(cached.status, .hit)
        XCTAssertEqual(cached.report.findings.map(\.id), report.findings.map(\.id))
        let cachedDesign = try XCTUnwrap(cached.report.scopedDesignFindings(.all).first)
        let cachedKey = try XCTUnwrap(FindingReviewKey(root: root, revision: oldSHA, finding: cachedDesign))
        XCTAssertEqual(cachedKey, key)
        XCTAssertEqual(try service.cache.currentReviews(root: root, revision: oldSHA)[cachedKey]?.status, .acceptable)
        var rules = SwiftQualityRules()
        rules.maximumParameters = 6
        let recomputed = service.loadOrCompute(snapshot: snapshot, metrics: metrics, rules: rules)
        XCTAssertEqual(recomputed.status, .stored)
        XCTAssertTrue(recomputed.report.scopedComplexityFindings(.all).isEmpty)
        let recomputedDesign = try XCTUnwrap(recomputed.report.scopedDesignFindings(.all).first)
        XCTAssertEqual(FindingReviewKey(root: root, revision: oldSHA, finding: recomputedDesign), key)
        XCTAssertEqual(try service.cache.currentReviews(root: root, revision: oldSHA)[key]?.status, .acceptable)
        XCTAssertEqual(recomputed.report.duplicateGroups.count, 1)
    }

    func testCodeQualityV6AppliesPathFilterToSelectedTree() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ args: [String]) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", root.path] + args
            process.environment = ["PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1",
                                   "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_AUTHOR_NAME": "Tester",
                                   "GIT_AUTHOR_EMAIL": "tester@example.test", "GIT_COMMITTER_NAME": "Tester",
                                   "GIT_COMMITTER_EMAIL": "tester@example.test"]
            let pipe = Pipe(); process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
        }
        _ = try git(["init", "-b", "main"])
        let repeated = (1...16).map { "let result\($0) = calculate(input\($0), config: value\($0))" }.joined(separator: "\n") + "\n"
        try repeated.write(to: root.appendingPathComponent("First.swift"), atomically: true, encoding: .utf8)
        try repeated.write(to: root.appendingPathComponent("Second.swift"), atomically: true, encoding: .utf8)
        _ = try git(["add", "."]); _ = try git(["commit", "-m", "A"])
        let sha = try git(["rev-parse", "HEAD"])
        let changes = ["First.swift", "Second.swift"].map { FileChange(path: $0, additions: 16, deletions: 0) }
        let snapshot = RepositorySnapshot(root: root, head: sha, shallow: false,
                                          commits: [Commit(id: sha, author: "Tester", email: "tester@example.test",
                                                           date: Date(), subject: "A", changes: changes)],
                                          fileSizes: ["First.swift": repeated.utf8.count, "Second.swift": repeated.utf8.count])
        var options = AnalysisOptions()
        options.pathQuery = "First"
        let report = CodeQualityAnalyzer().analyze(snapshot: snapshot, metrics: AnalysisEngine().compute(snapshot, options: options), options: options)
        XCTAssertEqual(report.inspectedFiles, 1)
        XCTAssertEqual(report.totalCandidateSourceFiles, 1)
        XCTAssertEqual(report.duplicateGroups.count, 0)
    }

}

// MARK: - Persistent Code Quality SQLite cache
final class CodeQualitySQLiteCacheTests: XCTestCase {
    private func fixture() throws -> (URL, RepositorySnapshot, RepositoryMetrics, CodeQualityCacheService) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let commit1 = Commit(id: "first", author: "Ada", email: "ada@example.test", date: Date(timeIntervalSince1970: 1), subject: "first",
                             changes: [FileChange(path: "Source/A.swift", additions: 3, deletions: 0)])
        let commit2 = Commit(id: "second", author: "Ada", email: "ada@example.test", date: Date(timeIntervalSince1970: 2), subject: "second",
                             changes: [FileChange(path: "Source/A.swift", additions: 1, deletions: 0)])
        // Empty selected revision: testing cache behavior independently of Git execution.
        let snapshot = RepositorySnapshot(root: root, head: "head1", shallow: false, commits: [commit1, commit2], fileSizes: [:], reference: "HEAD")
        let metrics = AnalysisEngine().compute(snapshot)
        return (root, snapshot, metrics, CodeQualityCacheService(cacheURL: root.appendingPathComponent("history-v2.sqlite")))
    }

    func testCodeQualityFirstComputeThenPersistentSQLiteHit() throws {
        let (root, snapshot, metrics, service) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let initial = service.loadOrCompute(snapshot: snapshot, metrics: metrics)
        XCTAssertEqual(initial.status, .stored)
        let reopened = CodeQualityCacheService(cacheURL: root.appendingPathComponent("history-v2.sqlite"))
        let second = reopened.loadOrCompute(snapshot: snapshot, metrics: metrics)
        XCTAssertEqual(second.status, .hit)
        XCTAssertEqual(second.report.inspectedFiles, initial.report.inspectedFiles)
        XCTAssertEqual(second.report.historicalOnlyPaths, initial.report.historicalOnlyPaths)
        XCTAssertEqual(second.report.scopedFindings(.all).map(\.path), initial.report.scopedFindings(.all).map(\.path))
    }

    func testCodeQualityOptionsRevisionAndThresholdsInvalidateResult() throws {
        let (root, snapshot, metrics, service) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(service.loadOrCompute(snapshot: snapshot, metrics: metrics).status, .stored)
        var filter = AnalysisOptions()
        filter.fileExtension = "swift"
        XCTAssertEqual(service.loadOrCompute(snapshot: snapshot, metrics: metrics, options: filter).status, .stored)
        XCTAssertEqual(service.loadOrCompute(snapshot: snapshot, metrics: metrics, options: filter).status, .hit)
        XCTAssertEqual(service.loadOrCompute(snapshot: snapshot, metrics: metrics, minimumLines: 12).status, .stored)
        var rules = SwiftQualityRules()
        rules.maximumParameters = 3
        XCTAssertEqual(service.loadOrCompute(snapshot: snapshot, metrics: metrics, rules: rules).status, .stored)
        XCTAssertEqual(service.loadOrCompute(snapshot: snapshot, metrics: metrics, rules: rules).status, .hit)
        XCTAssertEqual(service.loadOrCompute(snapshot: snapshot, metrics: metrics).status, .hit)
        rules = SwiftQualityRules()
        rules.maximumProtocolRequirements = 1
        XCTAssertEqual(service.loadOrCompute(snapshot: snapshot, metrics: metrics, rules: rules).status, .stored)
        XCTAssertEqual(service.loadOrCompute(snapshot: snapshot, metrics: metrics, rules: rules).status, .hit)
        let updated = RepositorySnapshot(root: root, head: "head2", shallow: false, commits: snapshot.commits, fileSizes: [:], reference: "HEAD")
        XCTAssertEqual(service.loadOrCompute(snapshot: updated, metrics: metrics).status, .stored)
        XCTAssertEqual(service.loadOrCompute(snapshot: snapshot, metrics: metrics).status, .stored,
                       "Superseded HEAD should be pruned to prevent unbounded cache growth")
    }

    func testCodeQualityCacheCorruptionTriggersRecompute() throws {
        let (root, snapshot, metrics, service) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(service.loadOrCompute(snapshot: snapshot, metrics: metrics).status, .stored)
        // Inject a damaged payload through the existing SQLite database.
        let database = root.appendingPathComponent("history-v2.sqlite")
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(database.path, &handle), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(handle, "UPDATE code_quality_results SET payload=x'00ff'", nil, nil, nil), SQLITE_OK)
        sqlite3_close(handle)
        XCTAssertEqual(service.loadOrCompute(snapshot: snapshot, metrics: metrics).status, .stored)
        XCTAssertEqual(service.loadOrCompute(snapshot: snapshot, metrics: metrics).status, .hit)
    }

    func testCodeQualityReportSerializationPreservesDuplicateGroups() throws {
        let (root, snapshot, _, service) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let complexity = SwiftQualityAnalyzer.analyze(
            "func example(a: Int, b: Int, c: Int, d: Int, e: Int, f: Int) {}",
            path: "Source/A.swift", kind: .production, rules: SwiftQualityRules())
        var design = SwiftDesignAnalysis()
        design.scan("public struct Example { public static var value = 0 }", path: "Source/B.swift", kind: .production)
        let findings = complexity + design.findings(rules: SwiftQualityRules())
        let first = DuplicateLocation(path: "Source/A.swift", startLine: 1, endLine: 12, kind: .production)
        let second = DuplicateLocation(path: "Source/B.swift", startLine: 3, endLine: 14, kind: .production)
        let group = DuplicateGroup(id: 0, locations: [first, second], lineCount: 12, preview: "let x = 1")
        let report = CodeQualityReport(findings: findings, inspectedSwiftFiles: 2, duplicates: [], duplicateGroups: [group],
                                       inspectedFiles: 2, skippedFiles: 0, skippedDetails: [],
                                       totalCandidateSourceFiles: 2, truncated: false, excludedNonCodeFiles: 0,
                                       historicalOnlyPaths: 0, revisionBasedScan: true)
        try service.cache.writeCodeQuality(report, root: root, reference: snapshot.reference,
                                           head: snapshot.head, configuration: "test-configuration", version: CodeQualityCacheService.algorithmVersion)
        let loaded = try XCTUnwrap(service.cache.readCodeQuality(root: root, reference: snapshot.reference,
                                            head: snapshot.head, configuration: "test-configuration", version: CodeQualityCacheService.algorithmVersion))
        XCTAssertEqual(loaded.duplicateGroups.count, 1)
        XCTAssertEqual(loaded.duplicateGroups[0].locations, [first, second])
        let cachedFinding = try XCTUnwrap(loaded.scopedFindings(.production).first)
        XCTAssertEqual(cachedFinding.rule, .parameterCount)
        XCTAssertEqual(cachedFinding.declarationName, "example")
        XCTAssertEqual(cachedFinding.measuredValue, 6)
        XCTAssertEqual(cachedFinding.threshold, 5)
        let designFinding = try XCTUnwrap(loaded.scopedDesignFindings(.production).first)
        XCTAssertEqual(designFinding.rule, .encapsulation)
        XCTAssertEqual(designFinding.points.map(\.construct), ["value"])
        try service.cache.writeCodeQuality(report, root: root, reference: snapshot.reference,
                                           head: snapshot.head, configuration: "old-version",
                                           version: CodeQualityCacheService.algorithmVersion - 1)
        XCTAssertNil(try service.cache.readCodeQuality(root: root, reference: snapshot.reference,
                                                       head: snapshot.head, configuration: "old-version",
                                                       version: CodeQualityCacheService.algorithmVersion))
        XCTAssertNil(try service.cache.readCodeQuality(root: root, reference: "other", head: snapshot.head,
                                                       configuration: "test-configuration", version: CodeQualityCacheService.algorithmVersion))
        XCTAssertNil(try service.cache.readCodeQuality(root: root, reference: snapshot.reference, head: snapshot.head,
                                                       configuration: "test-configuration", version: CodeQualityCacheService.algorithmVersion - 1))
    }
}

final class SwiftQualityRuleTests: XCTestCase {
    private func analyze(_ source: String, rules: SwiftQualityRules) -> [SourceQualityFinding] {
        var design = SwiftDesignAnalysis()
        design.scan(source, path: "App/Worker.swift", kind: .production)
        return SwiftQualityAnalyzer.analyze(source, path: "App/Worker.swift", kind: .production, rules: rules)
            + design.findings(rules: rules)
    }

    func testRulesReportEvidenceImportanceRecommendationsAndLineRanges() throws {
        let source = """
        final class Worker {
            func update(
                a: Int, b: Int, c: Int, d: Int, e: Int, f: Int
            ) {
                if a > 0 && b > 0 {
                    for value in [c, d] {
                        if value > 0 {
                            print(URLSession.shared, UserDefaults.standard, e, f)
                        }
                    }
                }
            }
        }
        """
        var rules = SwiftQualityRules()
        rules.maximumParameters = 5
        rules.maximumMethodLines = 3
        rules.maximumClassLines = 4
        rules.maximumComplexity = 4
        rules.maximumNesting = 2
        let findings = analyze(source, rules: rules)
        XCTAssertEqual(findings.count, 6)
        let byRule = Dictionary(uniqueKeysWithValues: findings.map { ($0.rule, $0) })
        for finding in findings {
            XCTAssertEqual(finding.path, "App/Worker.swift")
            XCTAssertFalse(finding.evidence.isEmpty)
            XCTAssertFalse(finding.recommendation.isEmpty)
        }
        XCTAssertEqual(byRule[.parameterCount]?.startLine, 2)
        XCTAssertEqual(byRule[.parameterCount]?.endLine, 4)
        XCTAssertTrue(try XCTUnwrap(byRule[.parameterCount]?.evidence).contains("6 parameters"))
        XCTAssertEqual(byRule[.methodLength]?.endLine, 12)
        XCTAssertTrue(try XCTUnwrap(byRule[.methodLength]?.evidence).contains("4 code lines"))
        XCTAssertEqual(byRule[.classSize]?.startLine, 1)
        XCTAssertEqual(byRule[.classSize]?.endLine, 13)
        XCTAssertEqual(byRule[.complexity]?.importance, .high)
        XCTAssertEqual(byRule[.complexity]?.declarationName, "update")
        XCTAssertEqual(byRule[.complexity]?.measuredValue, 5)
        XCTAssertEqual(byRule[.complexity]?.threshold, 4)
        XCTAssertEqual(byRule[.nesting]?.points.map(\.line), [5, 6, 7])
        XCTAssertEqual(Set(byRule[.responsibility]?.points.map(\.construct) ?? []), ["URLSession", "UserDefaults"])
        XCTAssertTrue(try XCTUnwrap(byRule[.complexity]?.evidence).contains("complexity 5"))
        XCTAssertTrue(try XCTUnwrap(byRule[.nesting]?.evidence).contains("3 control-flow levels at line 7"))
        XCTAssertEqual(byRule[.responsibility]?.importance, .advisory)
        let evidence = try XCTUnwrap(byRule[.responsibility]?.evidence)
        XCTAssertTrue(evidence.contains("Heuristic SRP"))
        XCTAssertTrue(evidence.contains("URLSession"))
        XCTAssertTrue(evidence.contains("UserDefaults"))
    }

    func testExactLimitsAndNestedTypeSignals() {
        let source = """
        class Worker {
            var session: URLSession
            struct Storage {
                let manager: FileManager
            }
            func update(_ input: Dictionary<String, Int>, callback: (Int, Bool) -> Void) {
                if input.isEmpty {
                    callback(0, false)
                }
            }
        }
        """
        var rules = SwiftQualityRules()
        rules.maximumParameters = 2
        rules.maximumComplexity = 2
        rules.maximumNesting = 1
        rules.maximumMethodLines = 2
        rules.maximumClassLines = 7
        XCTAssertTrue(analyze(source, rules: rules).isEmpty)
    }

    func testCommentsAndLiteralsDoNotProduceStructuralSignals() {
        let source = #"""
        struct Worker {
            let client: URLSession
            func work(a: Bool = 1 < 2, b: Int = 0) {
                // if while && UserDefaults
                /* outer /* nested */ class Foo { func go() {} } */
                let text = "if && UserDefaults \("guard { }")"
                let raw = #"if && UserDefaults "a quote""#
                let multiline = """
                if && UserDefaults { func fake(a: Int, b: Int) {} }
                """
                let regex = #/if while && UserDefaults/#
                let bareRegex = /if[\/]while && UserDefaults/
            }
        }
        """#
        var rules = SwiftQualityRules()
        rules.maximumParameters = 1
        rules.maximumComplexity = 1
        rules.maximumNesting = 0
        let findings = analyze(source, rules: rules)
        XCTAssertEqual(findings.map(\.rule), [.parameterCount])
        XCTAssertTrue(findings.first?.evidence.contains("2 parameters") == true)
    }

    func testComplexityEvidenceContainsOnlyCountedConstructsWithExactLines() throws {
        let source = """
        func process() {
            guard (ready && allowed) else { return }
            if flag || backup { run() }
            for item in items {
                while item.active { run() }
            }
            switch value {
            case 0: run()
            case 1: run()
            default: break
            }
            do { try run() } catch { recover() }
            repeat { run() } while flag
            let result = flag ? 1 : 0
            let text = "if && while"
            // guard || for
            func nested() { if flag { run() } }
        }
        """
        var rules = SwiftQualityRules()
        rules.maximumComplexity = 2
        let finding = try XCTUnwrap(analyze(source, rules: rules).first { $0.rule == .complexity })
        XCTAssertEqual(finding.points.map(\.construct),
                       ["guard", "&&", "if", "||", "for", "while", "case", "case", "catch", "repeat", "?:"])
        XCTAssertEqual(finding.points.map(\.line), [2, 2, 3, 3, 4, 5, 8, 9, 12, 13, 14])
        XCTAssertEqual(Set(finding.points.map(\.id)).count, finding.points.count)
        XCTAssertEqual(finding.measuredValue, 1 + finding.points.count)
        XCTAssertEqual(finding.startLine, 1)
        XCTAssertEqual(finding.endLine, 18)
        XCTAssertTrue(finding.highlights(line: 8))
        XCTAssertFalse(finding.highlights(line: 10))
        let reloaded = try JSONDecoder().decode(SourceQualityFinding.self, from: JSONEncoder().encode(finding))
        XCTAssertEqual(reloaded.points, finding.points)
        XCTAssertEqual(reloaded.measuredValue, finding.measuredValue)
    }

    func testElseIfAndRepeatWhileUseSiblingBranchesAndCountOnce() {
        let source = """
        func work() {
            if flag { print(1) }
            else if other { print(2) }
            else { print(3) }
            repeat { print(4) } while flag
            let choice: Int? = flag ? 1 : nil
            switch value {
            case 0: print(0)
            default: break
            }
        }
        """
        var rules = SwiftQualityRules()
        rules.maximumComplexity = 5
        rules.maximumNesting = 1
        let findings = analyze(source, rules: rules)
        XCTAssertEqual(findings.map(\.rule), [.complexity])
        XCTAssertTrue(findings.first?.evidence.contains("complexity 6") == true)
    }
}

final class SwiftDesignAnalysisTests: XCTestCase {
    func testReportsAllPrinciplesAndSeparatesMeasuredFacts() throws {
        var analysis = SwiftDesignAnalysis()
        analysis.scan("""
        enum Mode { case basic, advanced }
        protocol Store {
            func load()
            func save()
            var count: Int { get }
        }
        class Base { func run() {} }
        class Middle: Base {}
        class Client: Middle {
            public var count = 0 { didSet { print(count) } }
            public private(set) var controlled = 0
            private let disk: Disk = Disk()
            override func run() { Swift.fatalError("unsupported") }
            func fetch() { print(URLSession.shared, UserDefaults.standard) }
        }
        struct Disk {}
        """, path: "App/Design.swift", kind: .production)
        analysis.scan("""
        func first(_ mode: Mode, storage: any Store) {
            storage.load()
            switch mode {
            case .basic: break
            case .advanced: break
            }
        }
        func second(_ mode: Mode, storage: any Store) {
            storage.save()
            switch mode {
            case .basic: break
            case .advanced: break
            }
        }
        """, path: "Tests/Clients.swift", kind: .test)
        var rules = SwiftQualityRules()
        rules.maximumInheritanceDepth = 1
        rules.maximumProtocolRequirements = 2
        let findings = analysis.findings(rules: rules)
        let groups = Dictionary(grouping: findings, by: \.rule)

        XCTAssertEqual(Set(groups.keys), [.responsibility, .openClosed, .substitution, .interfaceSegregation,
                                          .dependencyInversion, .encapsulation, .inheritance, .abstractionSize])
        XCTAssertEqual(groups[.openClosed]?.map(\.startLine), [3, 10])
        XCTAssertEqual(groups[.openClosed]?.map(\.endLine), [6, 13])
        XCTAssertEqual(groups[.interfaceSegregation]?.count, 2)
        XCTAssertEqual(Set(groups[.interfaceSegregation]?.flatMap(\.points).map(\.line) ?? []), [2, 9])
        XCTAssertEqual(groups[.substitution]?.first?.points.first?.line, 13)
        XCTAssertTrue(groups[.substitution]?.first?.evidence.contains("App/Design.swift:7") == true)
        XCTAssertEqual(groups[.encapsulation]?.first?.startLine, 10)
        XCTAssertEqual(groups[.encapsulation]?.count, 1)
        XCTAssertEqual(groups[.inheritance]?.first?.measuredValue, 2)
        XCTAssertEqual(groups[.abstractionSize]?.first?.measuredValue, 3)
        XCTAssertEqual(groups[.dependencyInversion]?.first?.startLine, 12)
        XCTAssertEqual(groups[.responsibility]?.first?.points.map(\.line), [14, 14])
        XCTAssertEqual(Set(findings.filter { $0.rule.designEvidence == .measured }.map(\.rule)),
                       [.encapsulation, .inheritance, .abstractionSize])
        XCTAssertTrue(findings.allSatisfy { !$0.recommendation.isEmpty && !$0.evidence.isEmpty && $0.startLine <= $0.endLine })

        let report = CodeQualityReport(findings: findings, inspectedSwiftFiles: 2, duplicates: [], duplicateGroups: [],
                                       inspectedFiles: 2, skippedFiles: 0, skippedDetails: [],
                                       totalCandidateSourceFiles: 2, truncated: false, excludedNonCodeFiles: 0,
                                       historicalOnlyPaths: 0, revisionBasedScan: true)
        XCTAssertTrue(report.scopedComplexityFindings(.all).isEmpty)
        XCTAssertEqual(Set(report.scopedDesignFindings(.tests).map(\.rule)), [.openClosed, .interfaceSegregation])
        XCTAssertEqual(try JSONDecoder().decode(CodeQualityReport.self, from: JSONEncoder().encode(report))
            .scopedDesignFindings(.all).map(\.id), findings.map(\.id))
    }

    func testWorkingTreeReportIncludesBothDesignAndComplexityFindings() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "Example.swift"
        let source = """
        public struct Example {
            public static var value = 0
            func update(a: Int, b: Int, c: Int, d: Int, e: Int, f: Int) {}
        }
        """
        try source.write(to: root.appendingPathComponent(path), atomically: true, encoding: .utf8)
        let commit = Commit(id: "test", author: "Ada", email: "ada@example.test", date: Date(), subject: "Add example",
                            changes: [FileChange(path: path, additions: 4, deletions: 0)])
        let snapshot = RepositorySnapshot(root: root, head: commit.id, shallow: false,
                                          commits: [commit], fileSizes: [path: source.utf8.count])
        let report = CodeQualityAnalyzer().analyze(root: root, metrics: AnalysisEngine().compute(snapshot))
        XCTAssertEqual(report.scopedDesignFindings(.production).map(\.rule), [.encapsulation])
        XCTAssertEqual(report.scopedComplexityFindings(.production).map(\.rule), [.parameterCount])
        XCTAssertTrue(report.scopedDesignFindings(.tests).isEmpty)
    }

    func testConservativeSyntaxRulesExcludeTextAndOrdinaryDesigns() {
        var analysis = SwiftDesignAnalysis()
        analysis.scan("""
        enum Mode { case a, b }
        protocol Store { func load(); func save() }
        struct Disk {}
        class Base { func run() {} }
        class Client: Base {
            public private(set) var count = 0
            public var computed: Int { get { 0 } set {} }
            public let constant = 0
            private let disk: Disk
            init(disk: Disk) { self.disk = disk }
            override func run() { if Bool.random() { fatalError("conditional") }; super.run() }
            func work() {
                let text = "URLSession.shared and UserDefaults.standard"
                // URLSession.shared and UserDefaults.standard
                print(text)
            }
        }
        func one(_ mode: Mode, store: any Store) {
            store.load()
            switch mode { case .a: break; case .b: break }
        }
        func another(store: any Store) { store.load() }
        func full(store: any Store) { store.load(); store.save() }
        """, path: "App/Ordinary.swift", kind: .production)
        XCTAssertTrue(analysis.findings(rules: SwiftQualityRules()).isEmpty)
    }
}


final class FindingReviewTests: XCTestCase {
    private func finding(_ source: String = "public struct Settings { public static var flag = false }") throws -> SourceQualityFinding {
        var analysis = SwiftDesignAnalysis()
        analysis.scan(source, path: "Sources/Settings.swift", kind: .production)
        return try XCTUnwrap(analysis.findings(rules: SwiftQualityRules()).first { $0.rule == .encapsulation })
    }

    func testReviewHistoryAndLatestStatusSurviveReopeningAndIsolateRepositories() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = directory.appendingPathComponent("history.sqlite")
        let first = directory.appendingPathComponent("first")
        let second = directory.appendingPathComponent("second")
        let item = try finding()
        let key = try XCTUnwrap(FindingReviewKey(root: first, revision: "a", finding: item))
        let otherKey = try XCTUnwrap(FindingReviewKey(root: second, revision: "a", finding: item))
        let cache = RepositoryCache(url: database)
        XCTAssertTrue(try cache.currentReviews(root: first, revision: "a").isEmpty)

        let comment = "Публичная настройка предусмотрена API.\nСохранить совместимость."
        try cache.saveReview(FindingReview(key: key, finding: item, status: .acceptable, comment: comment))
        try cache.saveReview(FindingReview(key: otherKey, finding: item, status: .falsePositive))
        let reopened = RepositoryCache(url: database)
        XCTAssertEqual(try reopened.currentReviews(root: first, revision: "a")[key]?.comment, comment)
        XCTAssertEqual(try reopened.currentReviews(root: second, revision: "a")[otherKey]?.status, .falsePositive)
        XCTAssertTrue(try reopened.currentReviews(root: first, revision: "b").isEmpty)
        for status in [FindingReviewStatus.refactoringNeeded, .falsePositive, .notReviewed] {
            try reopened.saveReview(FindingReview(key: key, finding: item, status: status, comment: "  "))
            let saved = try XCTUnwrap(RepositoryCache(url: database).currentReviews(root: first, revision: "a")[key])
            XCTAssertEqual(saved.status, status)
            XCTAssertNil(saved.comment)
        }
        XCTAssertEqual(try reopened.reviewHistory(root: first).map(\.status),
                       [.notReviewed, .falsePositive, .refactoringNeeded, .acceptable])
        XCTAssertEqual(try reopened.reviewHistory(root: first).last?.comment, comment)
        XCTAssertEqual(try reopened.reviewHistory(root: second).count, 1)
    }

    func testSemanticKeyIgnoresTriviaAndSeparatesChangedEvidenceAndRevisions() throws {
        let root = FileManager.default.temporaryDirectory
        let original = try finding()
        let shifted = try finding("// Note\n\npublic struct Settings { public static var flag = false }")
        let changed = try finding("public struct Settings { public static var flag = true }")
        let first = try XCTUnwrap(FindingReviewKey(root: root, revision: "a", finding: original))
        XCTAssertNotEqual(original.startLine, shifted.startLine)
        XCTAssertEqual(first, FindingReviewKey(root: root, revision: "a", finding: shifted))
        XCTAssertEqual(first.element, FindingReviewKey(root: root, revision: "a", finding: changed)?.element)
        XCTAssertNotEqual(first, FindingReviewKey(root: root, revision: "a", finding: changed))
        XCTAssertNotEqual(first, FindingReviewKey(root: root, revision: "b", finding: original))
    }

    func testAdditiveMigrationPreservesCacheHitAndReviewAcrossRecomputation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = root.appendingPathComponent("history.sqlite")
        let service = CodeQualityCacheService(cacheURL: database)
        let snapshot = RepositorySnapshot(root: root, head: "a", shallow: false, commits: [], fileSizes: [:])
        let metrics = AnalysisEngine().compute(snapshot)
        try service.cache.write(snapshot)
        XCTAssertEqual(try service.cache.read(root: root, reference: snapshot.reference)?.head, snapshot.head)
        // Cache is populated before the first review operation creates its table.
        XCTAssertEqual(service.loadOrCompute(snapshot: snapshot, metrics: metrics).status, .stored)
        let item = try finding()
        let key = try XCTUnwrap(FindingReviewKey(root: root, revision: snapshot.head, finding: item))
        try service.cache.saveReview(FindingReview(key: key, finding: item, status: .acceptable))
        let reopened = CodeQualityCacheService(cacheURL: database)
        XCTAssertEqual(try reopened.cache.read(root: root, reference: snapshot.reference)?.head, snapshot.head)
        XCTAssertEqual(reopened.loadOrCompute(snapshot: snapshot, metrics: metrics).status, .hit)
        XCTAssertEqual(try reopened.cache.currentReviews(root: root, revision: snapshot.head)[key]?.status, .acceptable)
        var rules = SwiftQualityRules()
        rules.maximumProtocolRequirements = 1
        XCTAssertEqual(reopened.loadOrCompute(snapshot: snapshot, metrics: metrics, rules: rules).status, .stored)
        XCTAssertEqual(try reopened.cache.currentReviews(root: root, revision: snapshot.head)[key]?.status, .acceptable)
        let next = RepositorySnapshot(root: root, head: "b", shallow: false, commits: [], fileSizes: [:])
        XCTAssertEqual(reopened.loadOrCompute(snapshot: next, metrics: AnalysisEngine().compute(next)).status, .stored)
        XCTAssertTrue(try reopened.cache.currentReviews(root: root, revision: next.head).isEmpty)
        XCTAssertEqual(try reopened.cache.reviewHistory(root: root).first?.key, key)
    }

    func testEncapsulationRequiresContextAndRecognizesEventCallbacks() {
        var analysis = SwiftDesignAnalysis()
        analysis.scan("""
        open class ClosureEventMonitor {
            public var requestDidResume: ((Int) -> Void)?
            open var onFinish = { (code: Int) in print(code) }
            public var label = ""
            open var configuration = 0
            public static var sharedCount = 0
            open var observed = 0 { didSet { print(observed) } }
            public private(set) var protected = 0 { didSet { print(protected) } }
            public var monitoredCallback: ((Int) -> Void)? { didSet { print("changed") } }
        }
        """, path: "Sources/ClosureEventMonitor.swift", kind: .production)
        let findings = analysis.findings(rules: SwiftQualityRules())
        XCTAssertEqual(findings.filter { $0.rule == .encapsulation }.flatMap(\.points).map(\.construct),
                       ["sharedCount", "observed", "monitoredCallback"])
        XCTAssertTrue(findings.last?.evidence.contains("configurable callback") == true)
        XCTAssertTrue(findings.allSatisfy { $0.rule.reviewGuidance != nil && !$0.recommendation.contains("private(set)") })
    }

    func testProtocolWithDefaultedDifferencesReportsSizeWithoutISPSignal() throws {
        var analysis = SwiftDesignAnalysis()
        analysis.scan("""
        protocol Events {
            var queue: Int { get }
            func didOpen()
            func didClose()
        }
        extension Events {
            var queue: Int { 0 }
            func didOpen() {}
            func didClose() {}
        }
        struct Listener: Events {}
        func opening(listener: any Events) { listener.didOpen() }
        func closing(listener: any Events) { listener.didClose() }
        """, path: "Sources/Events.swift", kind: .production)
        var rules = SwiftQualityRules()
        rules.maximumProtocolRequirements = 2
        let findings = analysis.findings(rules: rules)
        XCTAssertFalse(findings.contains { $0.rule == .interfaceSegregation })
        let size = try XCTUnwrap(findings.first { $0.rule == .abstractionSize })
        XCTAssertTrue(size.evidence.contains("matching syntax: 3"))
        XCTAssertTrue(size.evidence.contains("Known conformers: 1"))
    }

    func testProtocolMeasurementIncludesMatchingDefaultsAndKnownConformance() throws {
        var analysis = SwiftDesignAnalysis()
        analysis.scan("""
        protocol Store { func load(); func save() }
        extension Store { func save() {} }
        struct Disk: Store { func load() {} }
        struct Other {}
        extension Other: Store { func load() {} }
        func reader(store: any Store) { store.load() }
        func writer(store: any Store) { store.save() }
        """, path: "Sources/Store.swift", kind: .production)
        var settings = SwiftQualityRules()
        settings.maximumProtocolRequirements = 1
        let findings = analysis.findings(rules: settings)
        let measured = try XCTUnwrap(findings.first { $0.rule == .abstractionSize })
        XCTAssertEqual(measured.rule.designEvidence, .measured)
        XCTAssertTrue(measured.evidence.contains("matching syntax: 1"))
        XCTAssertTrue(measured.evidence.contains("Known conformers: 2"))
        XCTAssertEqual(findings.filter { $0.rule == .interfaceSegregation }.map { $0.rule.designEvidence },
                       [.heuristic, .heuristic])
        XCTAssertTrue(findings.allSatisfy { $0.rule.reviewGuidance?.limitation.isEmpty == false })
    }
}
