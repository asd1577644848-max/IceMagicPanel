import Foundation

struct LoginPayload: Decodable {
    let accessToken: String
    let refreshToken: String?
    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        accessToken = try Self.stringValue(from: container, key: .accessToken)
        refreshToken = try Self.optionalStringValue(from: container, key: .refreshToken)
    }

    private static func stringValue(from container: KeyedDecodingContainer<CodingKeys>, key: CodingKeys) throws -> String {
        if let value = try? container.decode(String.self, forKey: key) { return value }
        if let value = try? container.decode(Int.self, forKey: key) { return String(value) }
        throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "Expected a string or number")
    }

    private static func optionalStringValue(from container: KeyedDecodingContainer<CodingKeys>, key: CodingKeys) throws -> String? {
        guard container.contains(key) else { return nil }
        if try container.decodeNil(forKey: key) { return nil }
        if let value = try? container.decode(String.self, forKey: key) { return value }
        if let value = try? container.decode(Int.self, forKey: key) { return String(value) }
        return nil
    }
}

struct UserProfile: Decodable {
    let balance: Double?
}

struct DashboardStats: Decodable {
    let balance: Double?
    let totalActualCost: Double?
    let totalTokens: Double?
    let todayActualCost: Double?
    let todayTokens: Double?
    let todayRequests: Int?
    enum CodingKeys: String, CodingKey {
        case balance
        case totalActualCost = "total_actual_cost"
        case totalTokens = "total_tokens"
        case todayActualCost = "today_actual_cost"
        case todayTokens = "today_tokens"
        case todayRequests = "today_requests"
    }

    var hasExpectedDashboardFields: Bool {
        totalActualCost != nil &&
        totalTokens != nil &&
        todayActualCost != nil &&
        todayTokens != nil &&
        todayRequests != nil
    }
}

struct DashboardTrendPoint: Decodable {
    let date: String
    let actualCost: Double?
    let totalTokens: Double?
    enum CodingKeys: String, CodingKey {
        case date
        case actualCost = "actual_cost"
        case totalTokens = "total_tokens"
    }
}

struct DashboardModel: Decodable, Identifiable {
    let model: String?
    let requests: Int?
    let totalTokens: Double?
    let actualCost: Double?

    var id: String { model ?? "unknown" }

    enum CodingKeys: String, CodingKey {
        case model, requests
        case totalTokens = "total_tokens"
        case actualCost = "actual_cost"
    }
}

struct DashboardModelsResponse: Decodable {
    let models: [DashboardModel]?
}

enum APIError: Error, Equatable {
    case invalidResponse
    case unauthorized
    case server(String)
    case endpointChanged
    case schemaChanged

    var isCompatibilityIssue: Bool {
        switch self {
        case .endpointChanged, .schemaChanged: return true
        default: return false
        }
    }

    var localizedDescription: String {
        switch self {
        case .invalidResponse: return "服务器返回的数据无法识别"
        case .unauthorized: return "账号或密码不正确"
        case .server(let message): return message
        case .endpointChanged, .schemaChanged: return "平台接口可能已更新"
        }
    }

    var diagnosticCategory: String {
        switch self {
        case .invalidResponse: return "invalid_response"
        case .unauthorized: return "unauthorized"
        case .server: return "server"
        case .endpointChanged: return "endpoint_changed"
        case .schemaChanged: return "schema_changed"
        }
    }
}

enum ServerMessage {
    static func sanitize(_ raw: String?, fallback: String) -> String {
        guard let raw else { return fallback }
        let printable = String(String.UnicodeScalarView(raw.unicodeScalars.map { scalar in
            scalar.value < 0x20 || scalar.value == 0x7F
                ? Unicode.Scalar(0x20)!
                : scalar
        }))
        let normalized = printable
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        guard !normalized.isEmpty else { return fallback }
        return String(normalized.prefix(160))
    }
}

final class IceMagicAPIClient {
    private let baseURL = "https://api.icemagic.cn/api/v1"
    private static let requestTimeout: TimeInterval = 20
    private let session: URLSession

    init(session: URLSession = IceMagicAPIClient.makeSession()) {
        self.session = session
    }

    private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = 30
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }

    func login(email: String, password: String) async throws -> StoredCredentials {
        let response = try await rawRequest("/auth/login", method: "POST", body: [
            "email": email,
            "password": password
        ])
        let payload = response["data"] as? [String: Any] ?? response
        guard let accessToken = stringValue(payload["access_token"]), !accessToken.isEmpty else {
            throw APIError.server("登录响应中没有 access_token")
        }
        guard let refreshToken = stringValue(payload["refresh_token"]), !refreshToken.isEmpty else {
            throw APIError.server("登录响应中没有 refresh_token")
        }
        return StoredCredentials(accessToken: accessToken, refreshToken: refreshToken)
    }

    func refresh(using refreshToken: String) async throws -> StoredCredentials {
        let result: LoginPayload = try await request("/auth/refresh", method: "POST", body: ["refresh_token": refreshToken])
        let refresh = result.refreshToken ?? refreshToken
        guard !result.accessToken.isEmpty, !refresh.isEmpty else { throw APIError.invalidResponse }
        return StoredCredentials(accessToken: result.accessToken, refreshToken: refresh)
    }

    func me(accessToken: String) async throws -> UserProfile {
        try await request("/auth/me", accessToken: accessToken)
    }

    func dashboardStats(accessToken: String) async throws -> DashboardStats {
        let stats: DashboardStats = try await request("/usage/dashboard/stats", accessToken: accessToken)
        guard stats.hasExpectedDashboardFields else { throw APIError.schemaChanged }
        return stats
    }

    func dashboardTrend(accessToken: String) async throws -> [DashboardTrendPoint] {
        try await dashboardTrend(accessToken: accessToken, granularity: "day")
    }

    func dashboardHourlyTrend(accessToken: String) async throws -> [DashboardTrendPoint] {
        try await dashboardTrend(accessToken: accessToken, granularity: "hour")
    }

    func dashboardTrend(
        accessToken: String,
        startDate: String,
        endDate: String,
        granularity: String
    ) async throws -> [DashboardTrendPoint] {
        let result: TrendResponse = try await request(
            "/usage/dashboard/trend?start_date=\(startDate)&end_date=\(endDate)&granularity=\(granularity)",
            accessToken: accessToken
        )
        guard let trend = result.trend else { throw APIError.schemaChanged }
        return trend
    }

    func dashboardModels(
        accessToken: String,
        startDate: String,
        endDate: String
    ) async throws -> DashboardModelsResponse {
        let result: DashboardModelsResponse = try await request(
            "/usage/dashboard/models?start_date=\(startDate)&end_date=\(endDate)&model_source=requested",
            accessToken: accessToken
        )
        guard result.models != nil else { throw APIError.schemaChanged }
        return result
    }

    // The billing module receives normalized response data only. It never
    // reads the keychain and does not persist any access token or raw body.
    func billingPayload(path: String, accessToken: String) async throws -> Data {
        let object = try await rawRequest(path, accessToken: accessToken)
        return try JSONSerialization.data(withJSONObject: object)
    }

    private func dashboardTrend(accessToken: String, granularity: String) async throws -> [DashboardTrendPoint] {
        let calendar = Calendar.current
        let end = Date()
        let start = calendar.date(byAdding: .day, value: -6, to: end) ?? end
        let trendStart = granularity == "hour"
            ? calendar.date(byAdding: .day, value: -1, to: end) ?? end
            : start
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return try await dashboardTrend(
            accessToken: accessToken,
            startDate: formatter.string(from: trendStart),
            endDate: formatter.string(from: end),
            granularity: granularity
        )
    }

    private func request<T: Decodable>(_ path: String, method: String = "GET", body: [String: String]? = nil, accessToken: String? = nil) async throws -> T {
        let object = try await rawRequest(path, method: method, body: body, accessToken: accessToken)
        do {
            if let payload = object["data"] {
                let payloadData = try JSONSerialization.data(withJSONObject: payload)
                return try JSONDecoder().decode(T.self, from: payloadData)
            }
            let directData = try JSONSerialization.data(withJSONObject: object)
            return try JSONDecoder().decode(T.self, from: directData)
        } catch {
            DebugLog.write("response schema validation failed for \(path)")
            throw APIError.schemaChanged
        }
    }

    private func rawRequest(_ path: String, method: String = "GET", body: [String: String]? = nil, accessToken: String? = nil) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: baseURL + path)!)
        request.httpMethod = method
        request.timeoutInterval = Self.requestTimeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("IceMagicPanel/1.0 (macOS)", forHTTPHeaderField: "User-Agent")
        if let accessToken { request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization") }
        if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body) }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
        DebugLog.write("response \(method) \(path) status=\(http.statusCode) type=\(http.value(forHTTPHeaderField: "Content-Type") ?? "unknown") bytes=\(data.count)")
        if http.statusCode == 401 { throw APIError.unauthorized }
        if [404, 405, 410].contains(http.statusCode) { throw APIError.endpointChanged }
        guard (200..<300).contains(http.statusCode) else {
            let message = Self.serverMessage(from: data, fallback: "服务器暂时无法处理请求")
            throw APIError.server("请求失败（HTTP \(http.statusCode)）：\(message)")
        }
        let object: [String: Any]
        do {
            guard let decoded = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw APIError.invalidResponse
            }
            object = decoded
            DebugLog.write("response JSON keys=\(object.keys.sorted().joined(separator: ","))")
        } catch let error as APIError {
            throw error
        } catch {
            throw APIError.invalidResponse
        }
        if let rawCode = object["code"] {
            let code: Int?
            if let number = rawCode as? NSNumber {
                code = number.intValue
            } else if let string = rawCode as? String {
                code = Int(string)
            } else {
                code = nil
            }
            if let code, code != 0 {
                throw APIError.server(ServerMessage.sanitize(object["message"] as? String, fallback: "请求失败"))
            }
        }
        return object
    }

    private static func serverMessage(from data: Data, fallback: String) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return fallback
        }
        return ServerMessage.sanitize(object["message"] as? String, fallback: fallback)
    }

    private func stringValue(_ value: Any?) -> String? {
        if let value = value as? String { return value }
        if let value = value as? NSNumber { return value.stringValue }
        return nil
    }
}

struct TrendResponse: Decodable {
    let trend: [DashboardTrendPoint]?
}
