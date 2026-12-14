import XCTest
@testable import LiveSplat
import LittleSetAccount

final class DiagnosticsTests: XCTestCase {
    func testSanitizeStripsUserPathsAndSecrets() {
        let home = URL(fileURLWithPath: "/Users").appendingPathComponent("sample-user")
        let raw = "Error at \(home.path)/Library/Logs/Live Set/live.log Bearer eyJhbGciOiJFZERTQSJ9.abc.def token=supersecret123"
        let clean = UsageReporter.sanitize(raw)
        XCTAssertFalse(clean.contains(home.lastPathComponent))
        XCTAssertFalse(clean.contains("eyJhbGciOiJFZERTQSJ9"))
        XCTAssertFalse(clean.contains("supersecret123"))
        XCTAssertTrue(clean.contains("~/Library/Logs/Live Set/live.log"))
        XCTAssertTrue(clean.contains("Bearer [redacted]"))
        XCTAssertTrue(clean.contains("token=[redacted]"))
    }

    func testSummarizeIPSTextExtractsExceptionAndTopFrames() throws {
        let ips = """
        {"app_name":"LiveSplat","timestamp":"2026-12-02 14:00:00.00 -0300"}
        {
          "exception": { "type": "EXC_BAD_ACCESS", "signal": "SIGSEGV" },
          "termination": { "indicator": "Namespace SIGNAL, Code 11" },
          "faultingThread": 0,
          "usedImages": [
            { "name": "LiveSplat" },
            { "name": "Metal" }
          ],
          "threads": [
            {
              "frames": [
                { "imageIndex": 0, "symbol": "MetalRoomOutput.draw", "imageOffset": 4096 },
                { "imageIndex": 1, "imageOffset": 256 }
              ]
            }
          ]
        }
        """
        let summary = try XCTUnwrap(CrashDiagnostics.summarizeIPSText(ips))
        XCTAssertEqual(summary.code, "ips_exc_bad_access")
        XCTAssertTrue(summary.detail.contains("SIGSEGV"))
        XCTAssertTrue(summary.detail.contains("LiveSplat:MetalRoomOutput.draw"))
        XCTAssertTrue(summary.detail.contains("Metal+0x100"))
    }
}
