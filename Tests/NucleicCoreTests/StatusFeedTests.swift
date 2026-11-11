import Foundation
import Testing

@testable import NucleicCore

/// Locks the parse + component-matching of the Claude (Atlassian Statuspage) and OpenAI
/// (incident.io) Atom status feeds. The bodies below are trimmed real captures (2026-06-20);
/// re-capture and diff if the indicator ever reads wrong after a feed format change.
struct StatusFeedTests {
    // MARK: - Claude (Statuspage dialect)

    /// Four incidents: an ACTIVE model outage titled by SKU ("Elevated errors
    /// on Claude Opus 4.8" — the shape Anthropic actually publishes, and the exact one the old
    /// narrow "claude api"/"claude code" patterns silently dropped), a resolved Claude API incident,
    /// an irrelevant Desktop model-picker incident, and an active local Claude Code CLI incident.
    /// Incident/1 mirrors the live 2026-07-02 overload incident.
    private static let claudeSample = Data("""
    <?xml version="1.0" encoding="UTF-8"?>
    <feed xml:lang="en-US" xmlns="http://www.w3.org/2005/Atom">
      <id>tag:status.claude.com,2005:/history</id>
      <link rel="alternate" type="text/html" href="https://status.claude.com"/>
      <link rel="self" type="application/atom+xml" href="https://status.claude.com/history.atom"/>
      <title>Claude Status - Incident History</title>
      <updated>2026-07-02T01:00:00Z</updated>
      <author><name>Claude</name></author>
      <entry>
        <id>tag:status.claude.com,2005:Incident/1</id>
        <published>2026-07-02T00:38:00Z</published>
        <updated>2026-07-02T00:58:00Z</updated>
        <link rel="alternate" type="text/html" href="https://status.claude.com/incidents/opus"/>
        <title>Elevated errors on Claude Opus 4.8</title>
        <content type="html">&lt;p&gt;&lt;strong&gt;Identified&lt;/strong&gt; - The issue has been identified and a fix is being implemented.&lt;/p&gt; &lt;p&gt;&lt;strong&gt;Investigating&lt;/strong&gt; - We are currently investigating this issue.&lt;/p&gt;</content>
      </entry>
      <entry>
        <id>tag:status.claude.com,2005:Incident/2</id>
        <published>2026-06-19T08:45:47Z</published>
        <updated>2026-06-19T08:45:48Z</updated>
        <link rel="alternate" type="text/html" href="https://status.claude.com/incidents/api"/>
        <title>Elevated error rates on the Claude API</title>
        <content type="html">&lt;p&gt;&lt;strong&gt;Resolved&lt;/strong&gt; - This incident has been resolved.&lt;/p&gt; &lt;p&gt;&lt;strong&gt;Investigating&lt;/strong&gt; - We are currently investigating this issue.&lt;/p&gt;</content>
      </entry>
      <entry>
        <id>tag:status.claude.com,2005:Incident/3</id>
        <published>2026-06-18T10:00:00Z</published>
        <updated>2026-06-18T12:00:00Z</updated>
        <link rel="alternate" type="text/html" href="https://status.claude.com/incidents/code"/>
        <title>Fable not available in the model picker in Claude Code Desktop</title>
        <content type="html">&lt;p&gt;&lt;strong&gt;Monitoring&lt;/strong&gt; - A fix has been implemented and we are monitoring the results.&lt;/p&gt;</content>
      </entry>
      <entry>
        <id>tag:status.claude.com,2005:Incident/4</id>
        <published>2026-06-18T09:00:00Z</published>
        <updated>2026-06-18T11:00:00Z</updated>
        <link rel="alternate" type="text/html" href="https://status.claude.com/incidents/cli"/>
        <title>Elevated errors in Claude Code CLI</title>
        <content type="html">&lt;p&gt;&lt;strong&gt;Investigating&lt;/strong&gt; - Local Claude Code CLI requests may fail.&lt;/p&gt;</content>
      </entry>
    </feed>
    """.utf8)

    @Test func parsesClaudeFeedAndFiltersToWatchedComponents() throws {
        let feed = try StatusFeedFetcher.parse(Self.claudeSample, provider: .claude)

        // The Desktop model-picker incident is excluded; local CLI, API, and model inference
        // incidents remain, including the SKU-titled outage the old patterns dropped.
        #expect(feed.incidents.count == 3)
        #expect(feed.incidents[0].title == "Elevated errors on Claude Opus 4.8")
        #expect(feed.incidents[1].title == "Elevated error rates on the Claude API")
        #expect(feed.incidents[2].title == "Elevated errors in Claude Code CLI")

        // The model outage matches its model family, and its live (topmost) state is Identified →
        // active. There is deliberately no broad `claude` catch-all: that was what made Console,
        // billing, docs, and integration incidents look like inference outages.
        let opus = feed.incidents[0]
        #expect(opus.components == ["Models"])
        #expect(opus.state == "Identified")
        #expect(!opus.isResolved)
        #expect(opus.url?.absoluteString == "https://status.claude.com/incidents/opus")

        // The API incident matches the API component; latest update is Resolved.
        let api = feed.incidents[1]
        #expect(api.components == ["API"])
        #expect(api.audience == .apiKey)
        #expect(api.state == "Resolved")
        #expect(api.isResolved)

        let code = feed.incidents[2]
        #expect(code.components == ["Claude Code"])
        #expect(code.state == "Investigating")
        #expect(!code.isResolved)
    }

    @Test func claudeActiveIncidentSurfaces() throws {
        let feed = try StatusFeedFetcher.parse(Self.claudeSample, provider: .claude)
        #expect(feed.hasActiveIncident)
        // The active model outage and the active Claude Code incident both surface; the resolved
        // API one does not.
        #expect(feed.activeIncidents.count == 2)
        #expect(feed.activeIncidents.contains { $0.title == "Elevated errors on Claude Opus 4.8" })
        #expect(feed.activeIncidents.contains { $0.components.contains("Claude Code") })
    }

    /// Current Statuspage JSON shapes: Console credit purchases are irrelevant even though their
    /// update mentions API errors; hosted Claude Code web sessions are not the local CLI; model
    /// inference applies to both auth paths; login/API-auth incidents apply only to their path.
    private static let claudeStatuspageSample = Data(#"""
    {
      "incidents": [
        {
          "id": "credits", "name": "Delays in credit purchases", "status": "monitoring",
          "updated_at": "2026-09-01T23:26:49.071Z",
          "incident_updates": [{"body":"Newly purchased credits were delayed, resulting in some Claude API requests receiving credit balance is too low errors."}],
          "components": [{"name":"Claude Console (platform.claude.com)"}]
        },
        {
          "id": "web", "name": "Elevated errors on Claude Code and Claude Cowork", "status": "investigating",
          "updated_at": "2026-08-28T17:22:02.478Z",
          "incident_updates": [{"body":"An upstream provider is affecting Claude Code on the web. Some web sessions may disconnect."}],
          "components": [{"name":"Claude Code"}, {"name":"Claude Cowork"}]
        },
        {
          "id": "models", "name": "Elevated errors for multiple models", "status": "identified",
          "updated_at": "2026-08-24T07:47:26.957Z",
          "incident_updates": [{"body":"Users are seeing elevated errors on requests to Claude Opus 5 and Fable 5."}],
          "components": [{"name":"Claude API (api.anthropic.com)"}, {"name":"Claude Code"}]
        },
        {
          "id": "subscription", "name": "Issues logging into Claude.ai", "status": "investigating",
          "updated_at": "2026-08-24T20:11:24.058Z",
          "incident_updates": [{"body":"Users are seeing errors logging in via subscriptions for Claude Code."}],
          "components": [{"name":"Claude Code"}]
        },
        {
          "id": "api-auth", "name": "Claude API key authentication errors", "status": "investigating",
          "updated_at": "2026-08-23T20:11:24.058Z",
          "incident_updates": [{"body":"Some users are seeing failures with API key authentication."}],
          "components": [{"name":"Claude API (api.anthropic.com)"}]
        }
      ]
    }
    """#.utf8)

    @Test func claudeJSONFiltersNonInferenceProductsAndTargetsAuthPath() throws {
        let feed = try StatusFeedFetcher.parse(Self.claudeStatuspageSample, provider: .claude)

        #expect(feed.incidents.map(\.id) == ["subscription", "models", "api-auth"])
        #expect(!feed.incidents.contains { $0.id == "credits" || $0.id == "web" })
        #expect(feed.incidents.first { $0.id == "models" }?.audience == .all)
        #expect(feed.incidents.first { $0.id == "subscription" }?.audience == .subscription)
        #expect(feed.incidents.first { $0.id == "api-auth" }?.audience == .apiKey)
        #expect(feed.activeIncidents(for: .oauth).map(\.id) == ["subscription", "models"])
        #expect(feed.activeIncidents(for: .apiKey).map(\.id) == ["models", "api-auth"])
    }

    // MARK: - OpenAI (incident.io dialect)

    /// Historical incident.io vocabulary: Login, FedRAMP, and Codex Cloud are irrelevant to a
    /// normal local Nucleic run; Codex API authentication and Codex access-token incidents target
    /// different auth paths; a broad local CLI incident applies to both.
    private static let openaiSample = Data("""
    <?xml version="1.0" encoding="utf-8"?>
    <feed xmlns="http://www.w3.org/2005/Atom">
      <id>https://status.openai.com/</id>
      <title>OpenAI status</title>
      <updated>2026-06-21T01:28:47.769Z</updated>
      <generator>incident.io</generator>
      <link rel="alternate" href="https://status.openai.com/"/>
      <subtitle>OpenAI status page updates</subtitle>
      <entry>
        <title type="html"><![CDATA[chatgpt.com access issues]]></title>
        <id>https://status.openai.com//incidents/login</id>
        <link href="https://status.openai.com//incidents/login"/>
        <updated>2026-06-19T05:23:27.053Z</updated>
        <content type="html"><![CDATA[<b>Status: Resolved</b><br/><br/>All impacted services have now fully recovered.<br/><br/><b>Affected components</b><ul><li>Login (Operational)</li></ul>]]></content>
      </entry>
      <entry>
        <title type="html"><![CDATA[Codex "Selected Model is at Capacity" Error]]></title>
        <id>https://status.openai.com//incidents/codex</id>
        <link href="https://status.openai.com//incidents/codex"/>
        <updated>2026-06-18T12:00:00.000Z</updated>
        <content type="html"><![CDATA[<b>Status: Resolved</b><br/><br/>All impacted services have now fully recovered.<br/><br/><b>Affected components</b><ul><li>CLI (Operational)</li><li>Codex API (Operational)</li><li>Codex Web (Operational)</li></ul>]]></content>
      </entry>
      <entry>
        <title type="html"><![CDATA[FedRAMP workspaces and API orgs have degraded performance]]></title>
        <id>https://status.openai.com//incidents/api</id>
        <link href="https://status.openai.com//incidents/api"/>
        <updated>2026-06-18T19:41:22.518Z</updated>
        <content type="html"><![CDATA[<b>Status: Investigating</b><br/><br/>We are still investigating the issue for the listed services.<br/><br/><b>Affected components</b><ul><li>API (Degraded performance)</li></ul>]]></content>
      </entry>
      <entry>
        <title type="html"><![CDATA[Elevated Codex API authentication errors]]></title>
        <id>https://status.openai.com//incidents/api-auth</id>
        <link href="https://status.openai.com//incidents/api-auth"/>
        <updated>2026-06-22T16:58:00.123Z</updated>
        <content type="html"><![CDATA[<b>Status: Identified</b><br/><br/>Some users may encounter errors when using Codex with API authentication.<br/><br/><b>Affected components</b><ul><li>Codex API (Degraded performance)</li></ul>]]></content>
      </entry>
      <entry>
        <title type="html"><![CDATA[Users may encounter issues using access token with Codex]]></title>
        <id>https://status.openai.com//incidents/access-token</id>
        <link href="https://status.openai.com//incidents/access-token"/>
        <updated>2026-06-23T11:03:00.456Z</updated>
        <content type="html"><![CDATA[<b>Status: Monitoring</b><br/><br/>We have applied a mitigation.<br/><br/><b>Affected components</b><ul><li>CLI (Degraded performance)</li></ul>]]></content>
      </entry>
      <entry>
        <title type="html"><![CDATA[Users may experience issues with Codex Cloud tasks]]></title>
        <id>https://status.openai.com//incidents/cloud</id>
        <link href="https://status.openai.com//incidents/cloud"/>
        <updated>2026-06-24T12:55:00.789Z</updated>
        <content type="html"><![CDATA[<b>Status: Investigating</b><br/><br/>We are investigating Codex Cloud task failures.<br/><br/><b>Affected components</b><ul><li>Codex Web (Degraded performance)</li></ul>]]></content>
      </entry>
    </feed>
    """.utf8)

    @Test func parsesOpenAIFeedAndFiltersToWatchedComponents() throws {
        let feed = try StatusFeedFetcher.parse(Self.openaiSample, provider: .openai)

        // Login-only, FedRAMP, and hosted Codex Cloud incidents are all dropped.
        #expect(feed.incidents.map(\.id).allSatisfy {
            !$0.hasSuffix("/login") && !$0.hasSuffix("/api") && !$0.hasSuffix("/cloud")
        })
        #expect(feed.incidents.count == 3)
        #expect(feed.incidents.map(\.id).map { String($0.split(separator: "/").last!) }
            == ["access-token", "api-auth", "codex"])

        // The Codex incident lists "Codex API", so it matches both watched components, in
        // provider-declared order (Codex, then APIs).
        let codex = try #require(feed.incidents.first { $0.id.hasSuffix("/codex") })
        #expect(codex.components == ["Codex", "APIs"])
        #expect(codex.isResolved)

        let apiAuth = try #require(feed.incidents.first { $0.id.hasSuffix("/api-auth") })
        #expect(apiAuth.audience == .apiKey)
        let accessToken = try #require(feed.incidents.first { $0.id.hasSuffix("/access-token") })
        #expect(accessToken.components == ["Codex"])
        #expect(accessToken.audience == .subscription)
        #expect(feed.activeIncidents(for: .oauth).map(\.id) == [accessToken.id])
        #expect(feed.activeIncidents(for: .apiKey).map(\.id) == [apiAuth.id])
    }

    @Test func openAIFractionalTimestampParses() throws {
        let feed = try StatusFeedFetcher.parse(Self.openaiSample, provider: .openai)
        let updated = try #require(
            (feed.incidents.first { $0.id.hasSuffix("/api-auth") })?.updatedAt)
        let components = Calendar(identifier: .gregorian)
            .dateComponents(in: TimeZone(identifier: "UTC")!, from: updated)
        #expect(components.year == 2026)
        #expect(components.month == 6)
        #expect(components.day == 22)
        #expect(components.hour == 16)
        #expect(components.minute == 58)
    }

    @Test func malformedFeedThrows() {
        #expect(throws: (any Error).self) {
            try StatusFeedFetcher.parse(Data("not a feed".utf8), provider: .claude)
        }
    }

    // MARK: - xAI (RSS feed)

    /// Three items: an API incident whose title mentions a "grok-imagine" model (must map to
    /// API only, not the Grok app, via bracket-prefix matching), an active Grok-app incident,
    /// and a Single Sign-On incident (dropped — not a watched component).
    private static let xaiSample = Data("""
    <?xml version="1.0" encoding="UTF-8" ?>
    <rss version="2.0" xmlns:atom="http://www.w3.org/2005/Atom">
      <channel>
        <title>xAI System Status</title>
        <link>https://status.x.ai</link>
        <description>Current status and incident history of xAI's services and systems</description>
        <atom:link href="https://status.x.ai/feed.xml" rel="self" type="application/rss+xml" />
        <lastBuildDate>Wed, 17 Jun 2026 16:43:50 GMT</lastBuildDate>
        <item>
          <title>[API (us-east-1.api.x.ai)] Requests Using grok-imagine Models have Reduced Success</title>
          <link>https://status.x.ai/api-us-east-1/INC2d87987d</link>
          <guid isPermaLink="false">INC2d87987d</guid>
          <description><![CDATA[<h3>Status: RESOLVED</h3><p>Severity: available</p><h4>Updates:</h4><div><p><strong>Wed, 17 Jun 2026 12:12:07 GMT</strong></p><h3>Issue Resolved</h3><p>The incident has been resolved.</p></div>]]></description>
          <pubDate>Wed, 17 Jun 2026 12:12:07 GMT</pubDate>
          <category>available</category>
          <category>resolved</category>
        </item>
        <item>
          <title>[Grok (Web)] 4.3 losing conversation context</title>
          <link>https://status.x.ai/grok-web/INC55</link>
          <guid isPermaLink="false">INC55</guid>
          <description><![CDATA[<h3>Status: INVESTIGATING</h3><p>Severity: degraded_performance</p><h4>Updates:</h4><div><p><strong>Mon, 15 Jun 2026 09:00:00 GMT</strong></p><h3>Investigating</h3><p>We are looking into it.</p></div>]]></description>
          <pubDate>Mon, 15 Jun 2026 09:00:00 GMT</pubDate>
          <category>degraded_performance</category>
          <category>investigating</category>
        </item>
        <item>
          <title>[Single Sign-On] Login errors for some users</title>
          <link>https://status.x.ai/sso/INC9</link>
          <guid isPermaLink="false">INC9</guid>
          <description><![CDATA[<h3>Status: RESOLVED</h3><p>Severity: available</p>]]></description>
          <pubDate>Sun, 14 Jun 2026 09:00:00 GMT</pubDate>
        </item>
      </channel>
    </rss>
    """.utf8)

    @Test func parsesXaiRSSFeedAndFiltersToWatchedComponents() throws {
        let feed = try StatusFeedFetcher.parse(Self.xaiSample, provider: .xai)

        // Single Sign-On isn't watched, so it's dropped.
        #expect(feed.incidents.count == 2)
        // Newest first.
        #expect(feed.incidents[0].id == "INC2d87987d")

        let api = feed.incidents[0]
        // Bracket-prefix matching: despite "grok-imagine" in the title, this is an API
        // incident — it must NOT be miscounted under the Grok app.
        #expect(api.components == ["API"])
        #expect(api.state == "RESOLVED")
        #expect(api.isResolved)
        #expect(api.url?.absoluteString == "https://status.x.ai/api-us-east-1/INC2d87987d")

        let grok = feed.incidents[1]
        #expect(grok.components == ["Grok"])
        #expect(grok.state == "INVESTIGATING")
        #expect(!grok.isResolved)
    }

    @Test func xaiActiveIncidentSurfaces() throws {
        let feed = try StatusFeedFetcher.parse(Self.xaiSample, provider: .xai)
        #expect(feed.activeIncidents.count == 1)
        #expect(feed.activeIncidents.first?.components == ["Grok"])
    }

    @Test func xaiRFC822TimestampParses() throws {
        let feed = try StatusFeedFetcher.parse(Self.xaiSample, provider: .xai)
        let updated = try #require(feed.incidents.first?.updatedAt)
        let components = Calendar(identifier: .gregorian)
            .dateComponents(in: TimeZone(identifier: "UTC")!, from: updated)
        #expect(components.year == 2026)
        #expect(components.month == 6)
        #expect(components.day == 17)
        #expect(components.hour == 12)
        #expect(components.minute == 12)
    }

    // MARK: - Model → provider mapping (drives failover)

    @Test func mapsModelsToProviders() {
        #expect(StatusProvider.forModel("claude-opus-4-8[1m]") == .claude)
        #expect(StatusProvider.forModel("claude-sonnet-4-6") == .claude)
        #expect(StatusProvider.forModel("gpt-5.5") == .openai)
        #expect(StatusProvider.forModel("gpt-5.4-mini") == .openai)
        #expect(StatusProvider.forModel("o3-mini") == .openai)
        #expect(StatusProvider.forModel("something-codex") == .openai)
        #expect(StatusProvider.forModel("grok-build") == .xai)
        #expect(StatusProvider.forModel("grok-imagine") == .xai)
        #expect(StatusProvider.forModel("mystery-model") == nil)
        #expect(StatusProvider.forModel(nil) == nil)
    }

    // MARK: - Parse reuse

    /// Parsing the same body twice (the 30 s poll's common case) yields equal results.
    @Test func parsingSameBodyTwiceYieldsEqualResults() throws {
        let first = try StatusFeedFetcher.parse(Self.claudeSample, provider: .claude)
        let second = try StatusFeedFetcher.parse(Self.claudeSample, provider: .claude)
        #expect(first == second)
        #expect(!first.incidents.isEmpty)
    }

    /// The unchanged-body shortcut must not serve a stale result once the bytes change.
    @Test func changedBodyIsParsedAgain() throws {
        let original = try StatusFeedFetcher.parse(Self.claudeSample, provider: .claude)
        let changed = Data(
            String(decoding: Self.claudeSample, as: UTF8.self)
                .replacingOccurrences(of: "Elevated errors on Claude Opus 4.8", with: "Elevated errors on Claude Sonnet 5")
                .utf8)
        let reparsed = try StatusFeedFetcher.parse(changed, provider: .claude)
        #expect(reparsed != original)
        #expect(reparsed.incidents.contains { $0.title == "Elevated errors on Claude Sonnet 5" })
        // And the original body still parses to its original result afterwards.
        #expect(try StatusFeedFetcher.parse(Self.claudeSample, provider: .claude) == original)
    }
}
