import XCTest
@testable import MuseLauncher

/// URLPolicy (Sources/URLPolicy.swift):
/// `upgradedHTTPSURL(_:) -> URL?`, `isMuseHost(_:) -> Bool`.
final class URLPolicyTests: XCTestCase {
    func testUpgradeHTTPToHTTPS() throws {
        XCTAssertEqual(
            URLPolicy.upgradedHTTPSURL(
                try XCTUnwrap(URL(string: "http://muse.ai/chat?x=1"))
            )?.absoluteString,
            "https://muse.ai/chat?x=1"
        )
        XCTAssertEqual(
            URLPolicy.upgradedHTTPSURL(
                try XCTUnwrap(URL(string: "http://muse.ai:80/a"))
            )?.absoluteString,
            "https://muse.ai/a"
        )
        XCTAssertEqual(
            URLPolicy.upgradedHTTPSURL(
                try XCTUnwrap(URL(string: "http://muse.ai:8080/a"))
            )?.absoluteString,
            "https://muse.ai:8080/a"
        )
    }

    func testUpgradeRejectsUnsafeOrNonHTTP() throws {
        XCTAssertNil(URLPolicy.upgradedHTTPSURL(
            try XCTUnwrap(URL(string: "https://muse.ai/"))
        ))
        XCTAssertNil(URLPolicy.upgradedHTTPSURL(
            try XCTUnwrap(URL(string: "http://user:pass@muse.ai/"))
        ))
        if let noHost = URL(string: "http:///nohost") {
            XCTAssertNil(URLPolicy.upgradedHTTPSURL(noHost))
        }
        let tooLong = "http://muse.ai/"
            + String(repeating: "a", count: 9000)
        XCTAssertNil(URLPolicy.upgradedHTTPSURL(
            try XCTUnwrap(URL(string: tooLong))
        ))
    }

    func testMuseHostIsExactOrSubdomain() {
        XCTAssertTrue(URLPolicy.isMuseHost("muse.ai"))
        XCTAssertTrue(URLPolicy.isMuseHost("chat.muse.ai"))
        XCTAssertFalse(URLPolicy.isMuseHost("evilmuse.ai"))
        XCTAssertFalse(URLPolicy.isMuseHost("muse.ai.evil.example"))
        XCTAssertFalse(URLPolicy.isMuseHost(nil))
        XCTAssertFalse(URLPolicy.isMuseHost(""))
    }
}

/// WorkflowPlanParser (Sources/Workflow.swift):
/// `parseVerdict(from:) -> CriticVerdict?`,
/// `parsePlan(from:allowedExternalIDs:)`
/// `-> Result<[WorkflowNode], ParseFailure>`.
final class WorkflowPlanParserTests: XCTestCase {
    func testParseVerdictExactTokens() {
        XCTAssertEqual(
            WorkflowPlanParser.parseVerdict(
                from: #"{"verdict":"PASS","reason":"ok"}"#
            )?.verdict, .pass
        )
        XCTAssertEqual(
            WorkflowPlanParser.parseVerdict(
                from: "REWORK\nmissing tests"
            )?.verdict,
            .rework
        )
        XCTAssertEqual(
            WorkflowPlanParser.parseVerdict(from: "REPLAN")?.verdict,
            .replan
        )
        XCTAssertNil(WorkflowPlanParser.parseVerdict(from: "NOT_PASS"))
        XCTAssertNil(WorkflowPlanParser.parseVerdict(from: "PASSWORD"))
        XCTAssertNil(WorkflowPlanParser.parseVerdict(from: "mostly ok"))
    }

    func testParsePlanMinimalAndRejectsCycleAndDuplicate() {
        let minimal = #"{"nodes":[{"id":"a","title":"T","instructions":"do it"}]}"#
        guard case .success(let nodes) =
            WorkflowPlanParser.parsePlan(from: minimal) else {
            return XCTFail("expected success")
        }
        XCTAssertEqual(nodes.map(\.id), ["a"])

        let cycle = """
        {"nodes":[
          {"id":"a","title":"A","instructions":"x","dependencies":["b"]},
          {"id":"b","title":"B","instructions":"y","dependencies":["a"]}
        ]}
        """
        guard case .failure(let cycleFailure) =
            WorkflowPlanParser.parsePlan(from: cycle) else {
            return XCTFail("expected cycle failure")
        }
        XCTAssertEqual(cycleFailure.message, "cycle")

        let duplicate = """
        {"nodes":[
          {"id":"a","title":"A","instructions":"x"},
          {"id":"a","title":"B","instructions":"y"}
        ]}
        """
        guard case .failure(let duplicateFailure) =
            WorkflowPlanParser.parsePlan(from: duplicate) else {
            return XCTFail("expected duplicate failure")
        }
        XCTAssertEqual(duplicateFailure.message, "duplicate_id")

        guard case .failure(let brokenFailure) =
            WorkflowPlanParser.parsePlan(from: "not json") else {
            return XCTFail("expected parse failure")
        }
        XCTAssertEqual(brokenFailure.message, "no_json")
    }
}

/// AccountQuotaProbe.parse (Sources/AccountQuota.swift):
/// `parse(_ raw: Any?) -> ParsedAccountQuota`.
final class AccountQuotaParseTests: XCTestCase {
    func testParseClampsAndParsesISO8601Reset() {
        let reset = ISO8601DateFormatter().string(
            from: Date().addingTimeInterval(3600)
        )
        let json = """
        {"freeRemaining":10,"freeTotal":100,"freeFraction":0.1,
         "extraRemaining":null,"extraTotal":null,"extraFraction":null,
         "planName":"Pro","resetAt":"\(reset)","unit":"messages","source":"dom"}
        """
        let parsed = AccountQuotaProbe.parse(json)
        XCTAssertEqual(parsed.freeRemaining, 10)
        XCTAssertEqual(parsed.freeTotal, 100)
        XCTAssertEqual(parsed.freeFraction, 0.1)
        XCTAssertEqual(parsed.planName, "Pro")
        XCTAssertNotNil(parsed.resetAt)
        XCTAssertFalse(parsed.isEmpty)
    }

    func testParseRejectsGarbageAndClampsOutOfRange() {
        XCTAssertTrue(AccountQuotaProbe.parse(nil).isEmpty)
        XCTAssertTrue(AccountQuotaProbe.parse("not json").isEmpty)
        let outOfRange =
            #"{"freeRemaining":-1,"freeTotal":1e12,"freeFraction":2}"#
        let parsed = AccountQuotaProbe.parse(outOfRange)
        XCTAssertNil(parsed.freeRemaining)
        XCTAssertNil(parsed.freeTotal)
        XCTAssertNil(parsed.freeFraction)
    }
}
