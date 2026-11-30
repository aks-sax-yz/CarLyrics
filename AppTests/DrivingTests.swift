import XCTest
@testable import CarLyrics

final class DrivingTests: XCTestCase {
    func testDrivingTurnsOnAbove15AndOffBelow5KmH() {
        let kmh = { (v: Double) in v / 3.6 }
        XCTAssertFalse(BackgroundKeepAlive.driving(was: false, speed: kmh(10)))  // slow: not yet
        XCTAssertTrue(BackgroundKeepAlive.driving(was: false, speed: kmh(20)))
        XCTAssertTrue(BackgroundKeepAlive.driving(was: true, speed: kmh(10)))    // slow traffic: still driving
        XCTAssertFalse(BackgroundKeepAlive.driving(was: true, speed: kmh(2)))    // red light: lyrics back
        XCTAssertTrue(BackgroundKeepAlive.driving(was: true, speed: -1))         // no GPS fix: keep
    }
}
