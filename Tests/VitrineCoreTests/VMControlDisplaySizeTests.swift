import XCTest
@testable import VitrineCore

final class VMControlDisplaySizeTests: XCTestCase {
    func testDisplaySizeRequestRoundTrips() throws {
        let request = VMControl.Request(op: .displaySize, width: 1920, height: 1080)
        let data = try JSONEncoder().encode(request)
        XCTAssertEqual(try JSONDecoder().decode(VMControl.Request.self, from: data), request)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["op"] as? String, "displaySize")
        XCTAssertEqual(json["width"] as? Int, 1920)
        XCTAssertEqual(json["height"] as? Int, 1080)

        let response = VMControl.Response(ok: true, width: 1920, height: 1080)
        XCTAssertEqual(try JSONDecoder().decode(VMControl.Response.self, from: JSONEncoder().encode(response)), response)
    }
}
