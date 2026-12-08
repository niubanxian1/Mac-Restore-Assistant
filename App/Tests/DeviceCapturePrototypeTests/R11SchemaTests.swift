import XCTest
@testable import DeviceCapturePrototype

final class R11SchemaTests: XCTestCase {
    func testSchemaGoldenFixtureRoundTrips() throws {
        let data = Data("""
        {"schemaVersion":1,"rules":[{"id":"r1","module":"mcdp29xx",
        "triggers":[{"kind":"log_regex","regex":"update_mcdp29xx"}],
        "recommendations":[{"order":0,"category":"power","text":"check PP1V8","confidence":"common_direction"}],
        "confidence":"common_direction"}]}
        """.utf8)
        let file = try DiagnosticKnowledgeSchema.decodeRuleFile(data)
        XCTAssertEqual(file.schemaVersion, 1)
        XCTAssertEqual(file.rules.first?.module, "mcdp29xx")
        XCTAssertEqual(file.rules.first?.triggers.first?.kind, .logRegex)
        XCTAssertNoThrow(try DiagnosticKnowledgeSchema.encodeRuleFile(file))
    }

    func testSchemaRejectsUnknownVersion() {
        let data = Data(#"{"schemaVersion":2,"rules":[]}"#.utf8)
        XCTAssertThrowsError(try DiagnosticKnowledgeSchema.decodeRuleFile(data))
    }
}
