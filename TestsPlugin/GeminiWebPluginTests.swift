import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import CodexBarCore

struct GeminiWebPluginTests {
    private static let usage = #"""
    )]}'
    [{"data":{"viewer":{"rpcs":{"getUsageInfo":{"subscriptionTier":"TIER1","pools":[
      {"poolType":"GXU_FIVE_HOURLY","percentageUsed":0.24,
       "gxu":{"windowRefreshesAt":"2026-10-15T05:43:53.558200Z"}},
      {"poolType":"GXU_WEEKLY","percentageUsed":0.01786011,
       "gxu":{"windowRefreshesAt":"2026-10-21T04:43:53.558273Z"}}
    ]}}}},"errors":[{"message":"Unrelated upsell unavailable"}]}]
    """#

    private static let ultraUsage = #"""
    [{"data":{"viewer":{"email":"ultra@example.com","rpcs":{"getUsageInfo":{"subscriptionTier":"TIER2","pools":[
      {"poolType":"GXU_FIVE_HOURLY","percentageUsed":0.12,
       "gxu":{"windowRefreshesAt":"2026-10-15T05:43:53.558200Z"}},
      {"poolType":"GXU_WEEKLY","percentageUsed":0.05,
       "gxu":{"windowRefreshesAt":"2026-10-21T04:43:53.558273Z"}}
    ]}}}}}]
    """#

    @Test(arguments: BundledPluginTestSupport.engines)
    func `Gemini app query maps fractions and caches the first validated session`(
        engine: ProviderPluginEngineKind) async throws
    {
        let fixture = Fixture([(200, Self.usage), (200, "must not be requested")])
        let accepted = AcceptedTrace()
        let usage = try await Self.fetch(engine, fixture: fixture, accepted: accepted)
        #expect(usage.primary?.usedPercent == 24)
        #expect(usage.primary?.windowMinutes == 300)
        #expect(usage.primary?.resetsAt != nil)
        #expect(abs((usage.secondary?.usedPercent ?? -1) - 1.786011) < 0.000_001)
        #expect(usage.secondary?.windowMinutes == 10080)
        #expect(usage.secondary?.resetsAt != nil)
        #expect(usage.identity?.loginMethod == "Pro")
        #expect(usage.identity?.accountEmail == nil)
        #expect(await fixture.requests == 1)
        #expect(await fixture.sessions == 1)
        #expect(accepted.count == 1)
    }

    @Test(arguments: BundledPluginTestSupport.engines)
    func `Ultra tier and viewer email map onto identity`(
        engine: ProviderPluginEngineKind) async throws
    {
        let fixture = Fixture([(200, Self.ultraUsage)])
        let usage = try await Self.fetch(engine, fixture: fixture)
        #expect(usage.primary?.usedPercent == 12)
        #expect(usage.secondary?.usedPercent == 5)
        #expect(usage.identity?.loginMethod == "Ultra")
        #expect(usage.identity?.accountEmail == "ultra@example.com")
        #expect(await fixture.requests == 1)
    }

    @Test(arguments: BundledPluginTestSupport.engines)
    func `unknown windows stay absent while a reported zero remains zero`(
        engine: ProviderPluginEngineKind) async throws
    {
        let body = #"""
        [{"data":{"viewer":{"rpcs":{"getUsageInfo":{"subscriptionTier":"UNRECOGNIZED","pools":[
          {"poolType":"GXU_FIVE_HOURLY","percentageUsed":null},
          {"poolType":"GXU_WEEKLY","percentageUsed":0,"gxu":{"windowRefreshesAt":"unknown"}}
        ]}}}}}]
        """#
        let usage = try await Self.fetch(engine, fixture: Fixture([(200, body)]))
        #expect(usage.primary == nil)
        #expect(usage.secondary?.usedPercent == 0)
        #expect(usage.secondary?.resetsAt == nil)
        #expect(usage.identity?.loginMethod == nil)
    }

    @Test(arguments: BundledPluginTestSupport.engines)
    func `accounts without reported quota do not manufacture empty bars`(engine: ProviderPluginEngineKind) async {
        let empty = #"[{"data":{"viewer":{"rpcs":{"getUsageInfo":{"pools":[]}}}}}]"#
        let signedOut = #"[{"data":{"viewer":null}}]"#
        let fixture = Fixture([(200, empty), (200, signedOut)])
        await #expect {
            try await Self.fetch(engine, fixture: fixture, sessionLimit: 1)
        } throws: { ($0 as? ProviderFetchClassifiedError)?.kind == .providerUnavailable }
        #expect(await fixture.sessions == 1)
    }

    @Test(arguments: BundledPluginTestSupport.engines)
    func `free default account advances to secondary authuser slot or next browser profile`(
        engine: ProviderPluginEngineKind) async throws
    {
        let empty = #"[{"data":{"viewer":{"rpcs":{"getUsageInfo":{"pools":[]}}}}}]"#
        let signedOut = #"[{"data":{"viewer":null}}]"#
        // Session 1 has authuser=0 without windows and no authuser=1; Session 2 has Ultra quota.
        let fixture = Fixture([(200, empty), (200, signedOut), (200, Self.ultraUsage)])
        let accepted = AcceptedTrace()
        let usage = try await Self.fetch(engine, fixture: fixture, sessionLimit: 2, accepted: accepted)
        #expect(usage.identity?.loginMethod == "Ultra")
        #expect(await fixture.sessions == 2)
        #expect(accepted.count == 1)
    }

    @Test(arguments: BundledPluginTestSupport.engines)
    func `signed out and redirected sessions allow the next browser candidate`(
        engine: ProviderPluginEngineKind) async throws
    {
        let fixture = Fixture([(302, ""), (200, #"[{"data":{"viewer":null}}]"#), (200, Self.usage)])
        let usage = try await Self.fetch(engine, fixture: fixture)
        #expect(usage.primary?.usedPercent == 24)
        #expect(await fixture.requests == 3)
        #expect(await fixture.sessions == 3)
    }

    @Test(arguments: BundledPluginTestSupport.engines)
    func `query drift stops browser traversal without echoing the response`(engine: ProviderPluginEngineKind) async {
        let fixture = Fixture([
            (200, #"[{"data":{},"errors":[{"message":"private-response"}]}]"#),
            (200, Self.usage),
        ])
        await #expect {
            try await Self.fetch(engine, fixture: fixture)
        } throws: { error in
            guard let error = error as? ProviderFetchClassifiedError else { return false }
            return error.kind == .parseFailure && !error.message.contains("private-response")
        }
        #expect(await fixture.requests == 1)
        #expect(await fixture.sessions == 1)
    }

    @Test(arguments: BundledPluginTestSupport.engines)
    func `HTML server errors keep their HTTP classification`(engine: ProviderPluginEngineKind) async {
        let fixture = Fixture([(503, "<html>Temporarily unavailable</html>")])
        await #expect {
            try await Self.fetch(engine, fixture: fixture)
        } throws: { ($0 as? ProviderFetchClassifiedError)?.kind == .providerUnavailable }
        // The host may retry this GET once; it must never try another browser's identity.
        #expect(await fixture.sessions == 1)
    }

    @Test(arguments: BundledPluginTestSupport.engines)
    func `disabled cookies never read a browser and validated sessions are cached`(
        engine: ProviderPluginEngineKind) async throws
    {
        let runtime = try BundledPluginTestSupport.runtime(
            "gemini-web", engine: engine, transport: Fixture([(200, Self.usage)]))
        let policy = try #require(runtime.manifest.cookiePolicy)
        #expect(policy.cache == .validatedSingleEntry)
        #expect(policy.allowsImportAttempt(runtime: .app, interaction: .background))
        await #expect {
            try await runtime.fetchUsage(cookieSource: .off, cookieSessionResolver: { _, _ in
                Issue.record("Disabled Gemini cookies reached the browser")
                return nil
            })
        } throws: { ($0 as? ProviderFetchClassifiedError)?.kind == .missingCredential }
    }

    private static func fetch(
        _ engine: ProviderPluginEngineKind,
        fixture: Fixture,
        sessionLimit: Int? = nil,
        accepted: AcceptedTrace? = nil) async throws -> UsageSnapshot
    {
        let runtime = try BundledPluginTestSupport.runtime("gemini-web", engine: engine, transport: fixture)
        return try await runtime.fetchUsage(
            cookieSessionResolver: { _, _ in await fixture.nextSession(limit: sessionLimit) },
            cookieSessionInvalidator: { _, _ in },
            cookieSessionValidator: { domain, id in
                #expect(domain == "gemini.google.com")
                accepted?.record(id)
            })
    }

    private final class AcceptedTrace: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: [String] = []

        func record(_ id: String) {
            self.lock.withLock { self.ids.append(id) }
        }

        var count: Int {
            self.lock.withLock { self.ids.count }
        }
    }

    private actor Fixture: ProviderHTTPTransport {
        let responses: [(Int, String)]
        var sessions = 0
        var requests = 0

        init(_ responses: [(Int, String)]) {
            self.responses = responses
        }

        func nextSession(limit: Int? = nil) -> ProviderPluginCookieSession? {
            let maxSessions = limit ?? self.responses.count
            guard self.sessions < maxSessions else { return nil }
            self.sessions += 1
            return .init(
                header: "SID=fixture-\(self.sessions)",
                source: "Synthetic",
                origin: "https://gemini.google.com")
        }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            let url = try #require(request.url)
            #expect(url.host == "gemini.google.com")
            #expect(url.path == "/_/BardChatUi/graphql/schemas/GEMINI_WEB_GRAPHQL/executeQuery")
            #expect(request.httpMethod == "GET")
            #expect(request.value(forHTTPHeaderField: "Cookie") == "SID=fixture-\(self.sessions)")
            let query = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            #expect(query.first { $0.name == "query_signature" }?.value ==
                "2/dWbCvkVB0X16r9NPnxifeOAAqdCqMf0xeWvau9yPy7g=")
            let variables = try #require(query.first { $0.name == "variables" }?.value)
            let actual = try #require(JSONSerialization.jsonObject(with: Data(variables.utf8)) as? NSDictionary)
            let expected = try #require(JSONSerialization.jsonObject(with: Data(#"""
            {"g1Request":{"entrypoints":["GEMINI_USAGE_SETTINGS_UPGRADE_BANNER"]},
             "workspaceRequest":{"recommendationsForSurfaceRequests":[]}}
            """#.utf8)) as? NSDictionary)
            #expect(actual == expected)
            let (code, body) = self.responses[min(self.requests, self.responses.count - 1)]
            self.requests += 1
            return try (Data(body.utf8), #require(HTTPURLResponse(
                url: url, statusCode: code, httpVersion: nil, headerFields: ["Retry-After": "0"])))
        }
    }
}
