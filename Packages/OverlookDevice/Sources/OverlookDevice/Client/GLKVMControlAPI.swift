import Foundation
import OverlookFoundation

public struct GLKVMTurnCredentials: Decodable, Sendable {
    public let password: String
    public let ttl: Int
    public let uris: [String]
    public let username: String

    public init(password: String, ttl: Int, uris: [String], username: String) {
        self.password = password
        self.ttl = ttl
        self.uris = uris
        self.username = username
    }
}

extension GLKVMClient {
    public func getTurnCredentials() async throws -> GLKVMTurnCredentials {
        let response = try await request(
            method: "GET",
            path: "api/turn/get_turn",
            responseType: GLKVMResponse<GLKVMTurnCredentials>.self
        )

        return response.result
    }

    public func getEDID() async throws -> String {
        let data = try await requestData(
            method: "GET",
            path: "api/upgrade/get_edid"
        )

        if let wrapped = try? SharedJSON.decode(GLKVMResponse<String>.self, from: data) {
            return wrapped.result
        }

        if let wrapped = try? SharedJSON.decode(GLKVMResponse<GLKVMJSONObject>.self, from: data) {
            if case .string(let s) = wrapped.result["edid"] {
                return s
            }
            if case .string(let s) = wrapped.result["EDID"] {
                return s
            }
        }

        if let s = String(data: data, encoding: .utf8) {
            return s
        }

        throw ClientError.decodingFailed
    }

    public func setEDID(_ edid: String) async throws {
        let boundary = "----geckoformboundary\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())"

        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8) ?? Data())
        body.append("Content-Disposition: form-data; name=\"edid\"\r\n\r\n".data(using: .utf8) ?? Data())
        body.append("\(edid)\r\n".data(using: .utf8) ?? Data())
        body.append("--\(boundary)--\r\n".data(using: .utf8) ?? Data())

        _ = try await requestData(
            method: "POST",
            path: "api/upgrade/edid",
            body: body,
            contentType: "multipart/form-data; boundary=\(boundary)"
        )
    }

    public func hidPrint(text: String, keymap: String? = nil, limit: Int? = nil, slow: Bool? = nil) async throws {
        var query: [URLQueryItem] = []
        if let keymap {
            query.append(URLQueryItem(name: "keymap", value: keymap))
        }
        if let limit {
            query.append(URLQueryItem(name: "limit", value: String(limit)))
        }
        if let slow {
            query.append(URLQueryItem(name: "slow", value: slow ? "true" : "false"))
        }
        let body = text.data(using: .utf8) ?? Data()
        _ = try await request(
            method: "POST",
            path: "api/hid/print",
            query: query,
            body: body,
            contentType: "text/plain; charset=utf-8",
            responseType: GLKVMResponse<GLKVMEmptyResult>.self
        )
    }

    public func sendHidShortcut(keys: [String]) async throws {
        try await postFormQuery(
            path: "api/hid/events/send_shortcut",
            query: [URLQueryItem(name: "keys", value: keys.joined(separator: ","))]
        )
    }

    public func sendHidKey(key: String, state: Bool? = nil, finish: Bool? = nil) async throws {
        var query: [URLQueryItem] = [URLQueryItem(name: "key", value: key)]
        if let state {
            query.append(URLQueryItem(name: "state", value: state ? "true" : "false"))
        }
        if let finish {
            query.append(URLQueryItem(name: "finish", value: finish ? "true" : "false"))
        }
        try await postFormQuery(path: "api/hid/events/send_key", query: query)
    }

    public func sendHidMouseButton(button: String, state: Bool? = nil) async throws {
        var query: [URLQueryItem] = [URLQueryItem(name: "button", value: button)]
        if let state {
            query.append(URLQueryItem(name: "state", value: state ? "true" : "false"))
        }
        try await postFormQuery(path: "api/hid/events/send_mouse_button", query: query)
    }

    public func sendHidMouseMove(toX: Int, toY: Int) async throws {
        try await postFormQuery(
            path: "api/hid/events/send_mouse_move",
            query: [
                URLQueryItem(name: "to_x", value: String(toX)),
                URLQueryItem(name: "to_y", value: String(toY)),
            ]
        )
    }

    public func sendHidMouseRelative(deltaX: Int, deltaY: Int) async throws {
        try await postFormQuery(
            path: "api/hid/events/send_mouse_relative",
            query: [
                URLQueryItem(name: "delta_x", value: String(deltaX)),
                URLQueryItem(name: "delta_y", value: String(deltaY)),
            ]
        )
    }

    public func sendHidMouseWheel(deltaX: Int, deltaY: Int) async throws {
        try await postFormQuery(
            path: "api/hid/events/send_mouse_wheel",
            query: [
                URLQueryItem(name: "delta_x", value: String(deltaX)),
                URLQueryItem(name: "delta_y", value: String(deltaY)),
            ]
        )
    }

    public func getAtxState() async throws -> ATXState {
        let response = try await request(
            method: "GET",
            path: "api/atx",
            cachePolicy: .reloadIgnoringLocalCacheData,
            responseType: GLKVMResponse<ATXState>.self
        )
        guard response.ok else { throw ATXError.rejected }
        return response.result
    }

    // The GL.iNet console sends a single click with the front-panel button name.
    public func performATXAction(_ button: ATXButton) async throws {
        do {
            let response = try await request(
                method: "POST",
                path: "api/atx/click",
                query: [URLQueryItem(name: "button", value: button.rawValue)],
                responseType: GLKVMResponse<GLKVMEmptyResult>.self
            )
            guard response.ok else { throw ATXError.rejected }
        } catch ClientError.httpError(let code, _) {
            throw ATXError.httpStatus(code)
        }
    }
}
