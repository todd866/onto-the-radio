import Network
import XCTest

final class SavedStationUITests: XCTestCase {
    @MainActor
    func testSaveAndPlayTheSameStationAfterServerStops() throws {
        continueAfterFailure = false
        let fixture = try StationFixture()
        let listening = expectation(description: "Loopback fixture listening")
        fixture.listener.stateUpdateHandler = { state in
            if case .ready = state { listening.fulfill() }
        }
        fixture.listener.start(queue: fixture.queue)
        defer { fixture.listener.cancel() }
        wait(for: [listening], timeout: 10)
        let server = "http://localhost:\(try XCTUnwrap(fixture.listener.port).rawValue)"
        let app = XCUIApplication()
        app.launchArguments = ["-onto.silentQA", "-otr.homeServerURL", server, "-otr.hubURL", server]
        app.launch()
        defer { app.terminate() }
        let localDestination = app.buttons["Playing locally"]
        XCTAssertTrue(localDestination.waitForExistence(timeout: 30))
        let save = app.buttons["Save Flight mix"]
        for _ in 0..<6 {
            if save.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(save.isHittable)
        save.tap()
        let saved = app.buttons["Retry download for Flight mix"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "2 of 3 downloaded"), object: saved)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        localDestination.tap()
        app.buttons["Library"].tap()
        app.buttons["Offline"].tap()
        let station = app.buttons["Flight mix"]
        XCTAssertTrue(station.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["2 offline"].exists)
        let library = XCTAttachment(screenshot: app.screenshot())
        library.name = "Offline library with one missing recording"
        library.lifetime = .keepAlways
        add(library)
        station.tap()
        app.alerts.buttons["Keep Mac"].tap()
        XCTAssertTrue(app.buttons["Controlling Mac Glancebar"].exists)
        station.tap()
        app.alerts.buttons["Play locally"].tap()
        let player = app.buttons["Open now playing"]
        XCTAssertEqual(player.value as? String, "First side")
        app.terminate()
        fixture.listener.cancel()
        app.launch()

        XCTAssertTrue(player.waitForExistence(timeout: 10))
        XCTAssertEqual(player.value as? String, "First side")
        XCTAssertFalse(app.buttons["More for Online only"].exists)
        app.buttons["Play"].tap()
        for expected in ["Second side", "First side", "Second side"] {
            app.buttons["Next track"].tap()
            XCTAssertEqual(player.value as? String, expected)
        }
        XCTAssertTrue(app.buttons["Pause"].exists)
        let playing = XCTAttachment(screenshot: app.screenshot())
        playing.name = "Second side playing after relaunch without a server"
        playing.lifetime = .keepAlways
        add(playing)
    }
}

/// A loopback-only home connector. One remote-only pick remains unavailable throughout the journey.
private final class StationFixture {
    let queue = DispatchQueue(label: "radio.fixture")
    let listener: NWListener
    private let prefix = UUID().uuidString
    private let audio = silentWave(seconds: 120)

    init() throws {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.receive(connection, accumulated: Data())
        }
    }

    private func receive(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, ended, error in
            guard let self, let data, error == nil else { connection.cancel(); return }
            let request = accumulated + data
            guard let end = request.range(of: Data("\r\n\r\n".utf8)) else {
                if ended || request.count > 8192 { connection.cancel(); return }
                self.receive(connection, accumulated: request)
                return
            }
            let headers = String(decoding: request[..<end.lowerBound], as: UTF8.self)
            let length = headers.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
            guard request.count - end.upperBound >= length else {
                if ended { connection.cancel(); return }
                self.receive(connection, accumulated: request)
                return
            }
            let path = headers.split(separator: " ").dropFirst().first?.split(separator: "?").first.map(String.init) ?? ""
            let (status, kind, body) = self.reply(path)
            var response = Data("HTTP/1.1 \(status)\r\nContent-Type: \(kind)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
            response.append(body)
            connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    private func reply(_ path: String) -> (String, String, Data) {
        var json: [String: Any]
        switch path {
        case "/api/home":
            let station: [String: Any] = ["kind": "station", "title": "Flight mix", "sub": "Three recordings",
                                          "station": ["id": "flight", "name": "Flight mix"]]
            json = ["shelves": [["id": "stations", "title": "Stations", "tiles": [station]]]]
        case "/api/queue":
            let picks = ["First side", "Online only", "Second side"].enumerated().map {
                ["s": "\(prefix)-\($0.offset)", "t": $0.element, "a": "Fixture"]
            }
            json = ["picks": picks]
        case "/api/v1/works": json = ["count": 0, "works": []]
        case "/api/v1/lenses": json = ["count": 0, "lenses": []]
        case "/api/v1/reputation": json = ["count": 0, "contributors": []]
        case "/api/glancebar/now": json = ["state": "paused"]
        case "/api/audio/\(prefix)-0", "/api/audio/\(prefix)-2": return ("200 OK", "audio/wav", audio)
        default: return ("404 Not Found", "text/plain", Data())
        }
        return ("200 OK", "application/json", (try? JSONSerialization.data(withJSONObject: json)) ?? Data())
    }
}
