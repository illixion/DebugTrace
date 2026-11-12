import Foundation
import Testing
@testable import DebugTrace

@MainActor
@Suite(.serialized) struct DebugTracePreviewTests {
    func surface() -> DebugSurface {
        let surface = DebugSurface(includeBuiltins: false)
        surface.register(.query("counts", "how many", releaseSafe: true) { _ in ["apps": 3] as JSONValue })
        surface.registerAttachment("extra.bin") { Data([1, 2, 3]) }
        surface.registerAttachment("deep/inner.txt") { Data("x".utf8) }
        return surface
    }

    // MARK: Folders

    @Test func foldersListOneLevelPerScreen() async throws {
        let stage = try await DebugTrace.stage(note: "n", surface: surface(), diagnostics: [])
        let top = stage.entries()
        let files = top.compactMap { entry -> String? in
            if case .file(let file) = entry { return file.path }
            return nil
        }
        #expect(files.contains("README.md") && files.contains("logs.txt") && files.contains("note.txt"))
        #expect(!files.contains { $0.contains("/") })
        guard case .folder(let name, let path, let count, let bytes)? = top.last else {
            Issue.record("the top level should end with the attachments folder")
            return
        }
        #expect(name == "attachments" && path == "attachments/")
        #expect(count == 2 && bytes == 4)

        let inside = stage.entries(in: path)
        #expect(inside.map(\.id) == ["attachments/extra.bin", "attachments/deep/"])
        #expect(stage.entries(in: "attachments/deep/").map(\.id) == ["attachments/deep/inner.txt"])
        #expect(stage.file("attachments/extra.bin")?.name == "extra.bin")
    }

    @Test func aFolderGoesWhenItsLastFileIsRemoved() async throws {
        var stage = try await DebugTrace.stage(surface: surface(), diagnostics: [])
        stage.remove("attachments/extra.bin")
        stage.remove("attachments/deep/inner.txt")
        #expect(!stage.entries().contains { $0.id == "attachments/" })
    }

    // MARK: Note

    @Test func noteIsReplacedWithoutGatheringAgain() async throws {
        var stage = try await DebugTrace.stage(note: "first", surface: surface(), diagnostics: [])
        let logs = try #require(stage.file("logs.txt")).data
        stage.setNote("second, with Bearer hunter2hunter2hunter2")
        #expect(stage.note == "second, with Bearer hunter2hunter2hunter2")
        let text = try #require(stage.file("note.txt")?.text)
        #expect(text.hasPrefix("second"))
        #expect(!text.contains("hunter2"), "the note is redacted like a captured one")
        #expect(stage.file("logs.txt")?.data == logs, "the other files are the ones already read")
        #expect(stage.files.filter { $0.path == "note.txt" }.count == 1)

        stage.setNote("")
        #expect(stage.note == nil && stage.file("note.txt") == nil)
        #expect(!stage.removed.contains("note.txt"), "an emptied note is not a file the person removed")
        DebugTrace.setCredential(nil)
        #expect(try DebugTrace.seal(stage).manifest.note == nil)

        stage.remove("note.txt")
        stage.setNote("third")
        #expect(stage.file("note.txt")?.text == "third" && !stage.removed.contains("note.txt"))
    }

    // MARK: Text

    @Test func textIsNumberedLinesAndLongOnesAreSplit() {
        let long = String(repeating: "a", count: DebugTraceFileText.maxLineLength + 5)
        let text = DebugTraceFileText(text: "one\n\(long)\nthree\n")
        #expect(text.lines.map(\.number) == [1, 2, 2, 3])
        #expect(text.lines.map(\.isContinuation) == [false, false, true, false])
        #expect(text.lines[1].text.count == DebugTraceFileText.maxLineLength && text.lines[2].text == "aaaaa")
        #expect(text.lines.map(\.id) == [0, 1, 2, 3])
        #expect(!text.reformatted)
    }

    @Test func compactJSONIsIndentedAndIndentedJSONIsLeftAlone() {
        let compact = DebugTraceFileText(text: #"{"a":{"b":[1,2]}}"#, isJSON: true)
        #expect(compact.reformatted && compact.lines.count > 3)
        let pretty = "{\n  \"a\" : 1\n}"
        let kept = DebugTraceFileText(text: pretty, isJSON: true)
        #expect(!kept.reformatted && kept.lines.map(\.text) == pretty.components(separatedBy: "\n"))
        // Not JSON despite the claim, and JSON-looking text in a log: both shown as written.
        #expect(!DebugTraceFileText(text: "{not json", isJSON: true).reformatted)
        #expect(!DebugTraceFileText(text: #"{"a":1}"#).reformatted)
        let file = DebugTraceStagedFile(path: "attachments/state.json", data: Data(#"{"a":1}"#.utf8), category: .appState, summary: "s")
        #expect(DebugTraceFileText(file).reformatted)
    }

    @Test func searchFindsLinesWhateverTheCase() {
        let text = DebugTraceFileText(text: "Signed in\nrefresh FAILED\nfailed again: Failed\n")
        #expect(text.matches("failed").map(\.number) == [2, 3])
        #expect(text.matches("  ").count == 3, "an empty query matches everything")
        #expect(text.matches("nothing").isEmpty)
        #expect(DebugTraceFileText.occurrences(of: "failed", in: "failed again: Failed") == [0..<6, 14..<20])
        #expect(DebugTraceFileText.occurrences(of: "", in: "abc").isEmpty)
        #expect(DebugTraceFileText.occurrences(of: "aa", in: "aaaa") == [0..<2, 2..<4])
    }

    @Test func logsAndBreadcrumbsOpenAtTheirEnd() async throws {
        let stage = try await DebugTrace.stage(surface: surface(), diagnostics: [])
        #expect(stage.file("logs.txt")?.opensAtEnd == true)
        #expect(stage.file("info.json")?.opensAtEnd == false)
        #expect(stage.file("snapshot.json")?.isCrashReport == false)
    }

    // MARK: Crash reports

    static let app = "AAAAAAAA-0000-0000-0000-000000000001"
    static let system = "BBBBBBBB-0000-0000-0000-000000000002"

    static func envelope(_ report: JSONValue, kinds: [String] = ["crash"], source: String) -> Data {
        let envelope: JSONValue = ["id": "abc123", "receivedAt": "2026-11-13T10:00:00Z", "source": .string(source),
                                   "kinds": .array(kinds.map(JSONValue.string)), "report": report]
        return envelope.serialized(pretty: true)
    }

    /// 27 and later, as stored: one `crashDiagnostic`, flat frames, names in `binaryInfo`.
    @Test func summarisesTheNewLayout() throws {
        let report: JSONValue = [
            "crashDiagnostic": [
                "signal": 5, "exceptionType": 6, "exceptionCode": 1, "terminationReason": "Namespace SIGNAL, Code 5",
                "callStackTree": [
                    "binaryInfo": [["uuid": .string(Self.app), "name": "App"], ["uuid": .string(Self.system), "name": "libsystem"]],
                    "callStackThreads": [
                        ["threadAttributed": false, "frames": [["binaryUUID": .string(Self.system), "offsetIntoBinaryTextSegment": 16, "depth": 0]]],
                        ["threadAttributed": true, "frames": [
                            ["binaryUUID": .string(Self.app), "offsetIntoBinaryTextSegment": 256, "depth": 0, "sampleCount": 1],
                            ["binaryUUID": .string(Self.system), "offsetIntoBinaryTextSegment": 32, "depth": 1, "sampleCount": 1],
                        ]],
                    ],
                ],
            ],
            "environment": ["applicationBuildVersion": "abc1234", "applicationVersion": "1.0.0",
                            "osVersion": ["platform": "visionOS", "number": "27.1", "buildNumber": "25N100"]],
            "timeRange": ["begin": "2026-11-12T08:00:00Z", "end": "2026-11-12T09:00:00Z"],
        ]
        let summary = try #require(DebugCrashSummary(Self.envelope(report, source: "MetricManager")))
        #expect(summary.id == "abc123" && summary.kinds == ["crash"] && summary.source == "MetricManager")
        #expect(summary.begin == "2026-11-12T08:00:00Z" && summary.end == "2026-11-12T09:00:00Z")
        let crash = try #require(summary.diagnostics.first)
        #expect(summary.diagnostics.count == 1 && crash.kind == "Crash")
        #expect(crash.facts == ["signal 5 (SIGTRAP)", "exception type 6", "exception code 1", "ended: Namespace SIGNAL, Code 5"])
        #expect(crash.build == "abc1234" && crash.version == "1.0.0" && crash.os == "visionOS 27.1 (25N100)")
        #expect(crash.blamed && crash.threadCount == 2 && crash.frameCount == 2)
        #expect(crash.frames.map(\.text) == ["App +0x100", "libsystem +0x20"])
    }

    /// Before 27: a list of diagnostics, each with its own meta data and nested frames.
    @Test func summarisesTheOlderLayout() throws {
        let report: JSONValue = [
            "crashDiagnostics": [[
                "diagnosticMetaData": ["appBuildVersion": "def5678", "appVersion": "0.9", "signal": 11, "osVersion": "visionOS 26.2 (23N50)"],
                "callStackTree": ["callStacks": [[
                    "threadAttributed": true,
                    "callStackRootFrames": [[
                        "binaryUUID": .string(Self.app), "binaryName": "App", "offsetIntoBinaryTextSegment": 512, "sampleCount": 1,
                        "subFrames": [
                            ["binaryName": "light", "offsetIntoBinaryTextSegment": 1, "sampleCount": 1],
                            ["binaryName": "libsystem", "offsetIntoBinaryTextSegment": 48, "sampleCount": 9],
                        ],
                    ]],
                ]]],
            ]],
            "hangDiagnostics": [["diagnosticMetaData": ["appBuildVersion": "def5678", "hangDuration": "20 sec"]]],
            "timeStampBegin": "2026-11-11 00:00:00", "timeStampEnd": "2026-11-11 23:59:00",
        ]
        let summary = try #require(DebugCrashSummary(Self.envelope(report, kinds: ["crash", "hang"], source: "MXMetricManager")))
        #expect(summary.begin == "2026-11-11 00:00:00")
        #expect(summary.diagnostics.map(\.kind) == ["Crash", "Hang"])
        let crash = summary.diagnostics[0]
        #expect(crash.facts == ["signal 11 (SIGSEGV)"] && crash.build == "def5678" && crash.os == "visionOS 26.2 (23N50)")
        #expect(crash.frames.map(\.text) == ["App +0x200", "libsystem +0x30"], "the busiest branch is followed")
        let hang = summary.diagnostics[1]
        #expect(hang.facts == ["hung for 20 sec"] && hang.frames.isEmpty && hang.threadCount == 0)
    }

    @Test func measurementsAndLongStacksAreShortened() throws {
        var frames: [JSONValue] = []
        for depth in 0..<40 {
            frames.append(["binaryName": "App", "offsetIntoBinaryTextSegment": .int(depth), "depth": .int(depth)])
        }
        let report: JSONValue = ["hangDiagnostic": [
            "hangDuration": ["unit": "s", "value": 2.5],
            "callStackTree": ["callStackThreads": [["frames": .array(frames)]]],
        ]]
        let hang = try #require(DebugCrashSummary(Self.envelope(report, kinds: ["hang"], source: "MetricManager"))?.diagnostics.first)
        #expect(hang.facts == ["hung for 2.50 s"])
        #expect(hang.frames.count == DebugCrashSummary.shownFrames && hang.frameCount == 40 && !hang.blamed)
    }

    @Test func whatIsNotAReportHasNoSummary() {
        #expect(DebugCrashSummary(Data("not json".utf8)) == nil)
        #expect(DebugCrashSummary(Data(#"{"id":"x"}"#.utf8)) == nil)
        let empty = DebugCrashSummary(Self.envelope(["n": 1], source: "test"))
        #expect(empty?.diagnostics.isEmpty == true)
    }

    @Test func aStagedCrashReportIsSummarised() async throws {
        let store = CrashReportTests.store()
        store.record(kinds: ["crash"], report: CrashReportTests.report, source: "test")
        let stage = try await DebugTrace.stage(surface: surface(), diagnostics: store.reports())
        let file = try #require(stage.entries(in: "crashes/").compactMap { entry -> DebugTraceStagedFile? in
            if case .file(let file) = entry { return file }
            return nil
        }.first)
        #expect(file.isCrashReport)
        let summary = try #require(DebugCrashSummary(file.data))
        #expect(summary.diagnostics.first?.kind == "Crash" && summary.diagnostics.first?.build == "abc1234")
    }
}
