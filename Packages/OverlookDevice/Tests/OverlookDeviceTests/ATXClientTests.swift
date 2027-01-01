import Foundation
import OverlookDevice
import OverlookFoundation
import Testing

// Only this in-memory protocol handles requests for the fictional KVM.
private final class SimulatedBoard: URLProtocol {
    nonisolated(unsafe) static var requests: [String] = []
    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var accept = true
    nonisolated(unsafe) static var loseClickReply = false
    nonisolated(unsafe) static var reportedPower = "on"

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        precondition(url.host == "board.invalid")
        Self.requests.append("\(request.httpMethod!) \(url.path)" + (url.query.map { "?" + $0 } ?? ""))
        let response = HTTPURLResponse(url: url, statusCode: Self.status, httpVersion: nil, headerFields: nil)!
        let json: String
        if request.httpMethod == "GET" {
            precondition(request.cachePolicy == .reloadIgnoringLocalCacheData)
            json = #"{"ok":true,"result":{"power":"\#(Self.reportedPower)","enabled":true,"busy":false}}"#
        } else {
            // The console uses one click route, one parameter, no wait flag and no body.
            precondition(url.path == "/api/atx/click" && request.httpMethod == "POST")
            if Self.loseClickReply {
                client!.urlProtocol(self, didFailWithError: URLError(.timedOut))
                return
            }
            precondition(request.httpBody == nil && request.httpBodyStream == nil)
            json = Self.accept ? #"{"ok":true,"result":{}}"# : #"{"ok":false,"result":{}}"#
        }
        client!.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client!.urlProtocol(self, didLoad: Data(json.utf8))
        client!.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized)
struct ATXClientTests {
    @MainActor
    @Test func standardClicksStatusChecksErrorsAndLostReplies() async throws {
        SimulatedBoard.requests = []
        SimulatedBoard.status = 200
        SimulatedBoard.accept = true
        SimulatedBoard.loseClickReply = false
        SimulatedBoard.reportedPower = "on"

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SimulatedBoard.self]
        let client = try GLKVMClient(host: "board.invalid", allowInsecureTLS: false, configuration: config)
        let model = ATXPower(target: "Simulated PC", read: { try await client.getAtxState() },
                             press: { try await client.performATXAction($0) }, isCurrent: { true }, pause: { _ in })
        let read = "GET /api/atx"
        await model.refresh()
        #expect(SimulatedBoard.requests == [read])
        let reset = "POST /api/atx/click?button=reset"
        let actions: [(ATXButton, String)] = [
            (.power, "POST /api/atx/click?button=power"),
            (.reset, reset),
            (.powerLong, "POST /api/atx/click?button=power_long"),
        ]
        for report in ["on", "off"] {
            SimulatedBoard.reportedPower = report
            SimulatedBoard.requests = []
            await model.refresh()
            #expect(SimulatedBoard.requests == [read] && model.buttonsEnabled)
            for (button, expected) in actions {
                SimulatedBoard.requests = []
                await model.pressButton(button)
                #expect(SimulatedBoard.requests == [read, expected, read])
                #expect(model.state?.poweredOn == (report == "on"))
            }
        }

        // A lost reply can mean the board already pressed the reset switch.
        SimulatedBoard.loseClickReply = true
        SimulatedBoard.requests = []
        await model.pressButton(.reset)
        await model.pressButton(.reset)
        #expect(SimulatedBoard.requests == [read, reset] && model.state == nil)
        SimulatedBoard.loseClickReply = false

        // A failed reset must never trigger another reset, a power click, or a power cycle.
        SimulatedBoard.requests = []
        SimulatedBoard.status = 500
        do {
            try await client.performATXAction(.reset)
            Issue.record("Server error treated as success")
        } catch ATXError.httpStatus(500) {}
        #expect(SimulatedBoard.requests == [reset])
        SimulatedBoard.status = 200
        SimulatedBoard.accept = false
        for (button, expected) in actions {
            SimulatedBoard.requests = []
            do {
                try await client.performATXAction(button)
                Issue.record("Rejected command treated as success")
            } catch ATXError.rejected {}
            #expect(SimulatedBoard.requests == [expected])
        }
    }
}
