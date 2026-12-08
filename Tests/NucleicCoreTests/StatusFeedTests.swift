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

    // MARK: - OpenAI (incident.io dialect)

    // MARK: - xAI (RSS feed)

    // MARK: - Model → provider mapping (drives failover)

    // MARK: - Parse reuse
}
