import Foundation
import OSLog

public struct GLKVMInitStatus: Decodable, Sendable {
    public let countryCode: String
    public let isInited: Bool

    public enum CodingKeys: String, CodingKey {
        case countryCode = "country_code"
        case isInited = "is_inited"
    }
}

public struct GLKVMAuthLoginResult: Decodable, Sendable {
    public let token: String?

    public enum CodingKeys: String, CodingKey {
        case token
        case authToken = "auth_token"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        token = try container.decodeIfPresent(String.self, forKey: .token)
            ?? container.decodeIfPresent(String.self, forKey: .authToken)
    }
}

public struct GLKVMTwoFactorStatus: Decodable, Sendable {
    public let enabled: Bool
}

extension GLKVMClient {
    public func isInited() async throws -> GLKVMInitStatus {
        let response = try await request(
            method: "GET",
            path: "api/init/is_inited",
            responseType: GLKVMResponse<GLKVMInitStatus>.self
        )

        return response.result
    }

    public func authCheck() async throws {
        _ = try await request(
            method: "GET",
            path: "api/auth/check",
            responseType: GLKVMResponse<GLKVMEmptyResult>.self
        )
    }

    /// Whether the device asks for a 2FA code at login. Answered without a session.
    /// Firmware without this endpoint (404) does not use 2FA. Any other error reply says
    /// nothing about 2FA and returns nil, which must not be read as "off".
    public func isTwoFactorEnabled() async throws -> Bool? {
        do {
            let response = try await request(
                method: "GET",
                path: "api/2fa/is_enabled",
                responseType: GLKVMResponse<GLKVMTwoFactorStatus>.self
            )
            return response.ok ? response.result.enabled : nil
        } catch ClientError.httpError(let statusCode, _) {
            return statusCode == 404 ? false : nil
        } catch ClientError.decodingFailed {
            return nil
        }
    }

    /// With 2FA enabled the device expects the code appended to the password, as its own
    /// login page sends it.
    public func authLogin(user: String = "admin", password: String, twoFactorCode: String? = nil) async throws -> String {
        let passwd = password + (twoFactorCode ?? "")
        let boundary = "----OverlookBoundary\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"

        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8) ?? Data())
        body.append("Content-Disposition: form-data; name=\"user\"\r\n\r\n".data(using: .utf8) ?? Data())
        body.append("\(user)\r\n".data(using: .utf8) ?? Data())
        body.append("--\(boundary)\r\n".data(using: .utf8) ?? Data())
        body.append("Content-Disposition: form-data; name=\"passwd\"\r\n\r\n".data(using: .utf8) ?? Data())
        body.append("\(passwd)\r\n".data(using: .utf8) ?? Data())
        body.append("--\(boundary)--\r\n".data(using: .utf8) ?? Data())

        let url = try makeURL(path: "api/auth/login")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let (data, http) = try await performValidated(request, extractErrorMessage: false)

        if let wrapped = try? SharedJSON.decode(GLKVMResponse<GLKVMAuthLoginResult>.self, from: data) {
            if let token = wrapped.result.token, !token.isEmpty {
                return token
            }
            if wrapped.ok == false {
                let bodyString = String(data: data, encoding: .utf8)
                throw ClientError.httpError(statusCode: http.statusCode, body: bodyString)
            }
        }

        if let token = authTokenFromSetCookieHeaders(in: http, for: url) {
            return token
        }

        glkvmLogger.error("login succeeded but no auth token was found for \(url.path, privacy: .public) (status=\(http.statusCode), bytes=\(data.count))")
        throw ClientError.decodingFailed
    }
}

private func authTokenFromSetCookieHeaders(in response: HTTPURLResponse, for url: URL) -> String? {
    var headerFields: [String: String] = [:]
    for (key, value) in response.allHeaderFields {
        headerFields[String(describing: key)] = String(describing: value)
    }

    return HTTPCookie
        .cookies(withResponseHeaderFields: headerFields, for: url)
        .first(where: { $0.name == "auth_token" })?
        .value
}
