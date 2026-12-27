import XCTest
@testable import AuriCore

final class SanityTests: XCTestCase {
    func testWindowSamples() {
        XCTAssertEqual(BirdNetCoreMLRecognizer.windowSamples, 96_000)
    }

    func testModelSampleRate() {
        XCTAssertEqual(BirdNetCoreMLRecognizer.modelSampleRate, 32_000)
    }
}
