import XCTest
import Darwin
@testable import LaunchBoardCore

final class DefinitionReaderTests: XCTestCase {
    func kind(_ data: Data) -> DefinitionIssue.Kind? {
        if case let .issue(kind) = DefinitionReader.classify(data) { return kind }
        return nil
    }
    func encoded(_ value: Any) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
    }
    func testStructuresAndLimits() throws {
        XCTAssertEqual(kind(try encoded([String: String]())), .emptyDefinition)
        XCTAssertEqual(kind(Data()), .invalidPlist)
        XCTAssertEqual(kind(Data("not a plist".utf8)), .invalidPlist)
        XCTAssertEqual(kind(try encoded(["value"])), .notDictionary)
        XCTAssertEqual(kind(try encoded(["Program": "/synthetic"])), .missingLabel)
        for label: Any in [42, "", "   "] {
            XCTAssertEqual(kind(try encoded(["Label": label])), .invalidLabel)
        }
        XCTAssertEqual(kind(Data(repeating: 0, count: DefinitionReader.limit)), .tooLarge)
        XCTAssertNil(kind(try encoded(["Label": "dev.example.valid"])))
    }
    func testReadFailuresAndBoundedRead() throws {
        XCTAssertEqual(DefinitionReader.readError(EACCES), .permissionDenied)
        XCTAssertEqual(DefinitionReader.readError(EPERM), .permissionDenied)
        XCTAssertEqual(DefinitionReader.readError(ENOENT), .disappeared)
        XCTAssertEqual(DefinitionReader.readError(EIO), .unreadableDefinition)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        if case let .issue(kind) = DefinitionReader.read(url) { XCTAssertEqual(kind, .disappeared) }
        else { XCTFail("Missing file must fail") }
        try Data(repeating: 0, count: DefinitionReader.limit + 1).write(to: url)
        if case let .issue(kind) = DefinitionReader.read(url) { XCTAssertEqual(kind, .tooLarge) }
        else { XCTFail("Oversized file must fail") }
    }
    func testEmptyDefinitionsDoNotInventServiceOrHideRuntime() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try encoded([String: String]()).write(to: root.appendingPathComponent("dev.example.loaded.plist"))
        let result = ServiceLoader.scan(runtime: ["dev.example.loaded": RuntimeEntry(pid: 42, exit: 0)], domain: "gui/501",
            roots: [DefinitionRoot(url: root, domain: "gui/501", observed: true)])
        XCTAssertEqual(result.services.count, 1)
        XCTAssertEqual(result.services.first?.runtime?.pid, 42)
        XCTAssertNil(result.services.first?.path)
        XCTAssertEqual(result.issues.map(\.kind), [.emptyDefinition])
        XCTAssertFalse(result.issues[0].isWarning)
        XCTAssertEqual(DefinitionIssue.summary(result.issues), "빈 정의 파일 1개 · 서비스 정의 없음")
        let mixed = result.issues + [DefinitionIssue(kind: .permissionDenied, path: "/synthetic")]
        XCTAssertEqual(DefinitionIssue.summary(mixed), "정의 확인 필요 1개 · 빈 정의 파일 1개 · 서비스 정의 없음")
    }
}
