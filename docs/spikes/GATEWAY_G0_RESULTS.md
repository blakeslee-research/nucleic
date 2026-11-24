# Gateway G0 spike: vendor connector requirements, MCP authorization, certificates, injection defenses

Research half of wave G0 of [HYDRANGEA_EXTERNAL_AGENT_GATEWAY_PLAN](../../hydrangea/docs/HYDRANGEA_EXTERNAL_AGENT_GATEWAY_PLAN.md)
(Track G in [HYDRANGEA_PLATFORM_PLAN](../../hydrangea/docs/HYDRANGEA_PLATFORM_PLAN.md)). It answers the plan's risk R1, that vendor
requirements are unknown, from primary sources only. No product code. Status: research done 2026-11-11. The prototype half (an ACME
round trip and an R2 forwarder) is a separate worker's, in [gateway-g0](gateway-g0/) and the section
[Prototype results](#prototype-results-certificate-round-trip-and-forwarder) below.

Section numbers refer to the plan. Its authorization design is §2.4, reachability §2.2, TLS and certificates §2.3, prompt injection §4,
waves §7 and risks §9. (The G0 brief called these "section 3 on authorization" and "section 2 on reachability and TLS".)

## Verdict

- **No named agent is header-only. All three take OAuth.** ChatGPT, and so Dots, cannot send a custom API key at all. Claude's
  request headers are a beta for a limited set of organizations, entered by an organization Owner, and Duet is sold only on individual
  plans. Grok Bot's custom connector form has optional HTTP headers **and** an OAuth Client ID and Secret. The bearer fallback (plan
  Q4) therefore serves at most Grok Bot, and OAuth is the first thing to build.
- **Client registration splits by vendor.** ChatGPT and Claude both use Client ID Metadata Documents (CIMD) when the authorization
  server advertises them, and fall back to Dynamic Client Registration (DCR) otherwise. Grok Bot documents only a pasted Client ID,
  which is pre-registration. The plan's "CIMD from an allowlist, DCR off, pre-registration supported" fits all three.
- **The current MCP revision is 2026-07-28, and it changes more than authorization.** DCR is now deprecated. The protocol is
  stateless: no `initialize`, no `Mcp-Session-Id`, a new `server/discover`. Tasks moved to an extension, and elicitation became the
  multi round-trip pattern. Claude documents only the 2025-03-26 to 2025-11-25 authorization revisions, so the gateway must serve both
  2025-11-25 and 2026-07-28 clients.
- **A tool call cannot wait for a human.** Claude gives a tool call 240 seconds and the OAuth discovery, registration and token
  endpoints 10 seconds. A dispatch that needs an L3 card must return a pending handle at once and be polled. That reshapes G4, G5 and G7.
- **Certificates: DNS-01 and TLS-ALPN-01 both work for the design. Lifetimes fall to 64 days on 2027-02-10 and 45 days on 2028-02-16
  at Let's Encrypt.** ACME Renewal Information (ARI) is recommended and exempts renewals from rate limits, so G1 should build it. A
  DNS token scoped to one TXT record exists at deSEC and Route 53 but not at Cloudflare, where the scope is a whole zone (a CNAME
  delegation works around it). IP-address certificates exist, but only as 160-hour certificates without DNS-01: not a v1 path.
- **The injection research the plan cites checks out.** Two corrections: *The Attacker Moves Second* broke 12 recent defenses, not
  "most published" ones, and the plan's six design-pattern names and the Plan-Then-Execute caveat match the paper. MCP's own
  2026-07-28 best practices add one requirement the plan lacks: server-minted handles (dispatch, session, lease ids) must be bound to
  the caller and never treated as authentication.

## Sources and method

Every source below was read on **2026-11-11** with a web fetch of the page itself. Where a page was unreachable it is listed as not
read, and nothing from it is used as a finding. Search-engine summaries were used only to find pages. Pages that carry no date are
marked "undated", so a vendor can change them silently; the live test (G9) re-checks them.

| Id | Source | URL | Page date |
|---|---|---|---|
| X1 | xAI, Grok connectors | https://docs.x.ai/grok/connectors | undated |
| X2 | xAI, Custom MCP server tunneling | https://docs.x.ai/grok/connectors/custom-mcp-tunneling | undated |
| X3 | xAI, Grok Bot: Use the computer and apps | https://docs.x.ai/grok-bot/computer-and-apps | undated |
| X4 | xAI, Grok Bot security | https://docs.x.ai/grok-bot/security | undated |
| X5 | xAI, How Grok Bot works | https://docs.x.ai/grok-bot/how-grok-bot-works | undated |
| X6 | xAI, Grok Bot changelog | https://x.ai/changelog/bot | **not read** (HTTP 403) |
| O1 | OpenAI, Add custom MCP server | https://developers.openai.com/api/docs/guides/custom-mcp-server | undated |
| O2 | OpenAI, Connect and test your plugin | https://developers.openai.com/plugins/deploy/connect-chatgpt | undated |
| O3 | OpenAI, Plugin authentication | https://developers.openai.com/plugins/build/auth | undated; links MCP 2026-07-28 |
| O4 | OpenAI, Build an MCP server | https://developers.openai.com/plugins/build/mcp-server | undated |
| O5 | OpenAI, IP addresses | https://developers.openai.com/api/docs/guides/ip-addresses | undated |
| O6 | OpenAI, Meet dots | https://learn.chatgpt.com/docs/dots | undated |
| O7 | OpenAI, Dots admin guide | https://learn.chatgpt.com/docs/enterprise/dots-admin-guide | undated |
| O8 | OpenAI, Model Context Protocol (ChatGPT) | https://learn.chatgpt.com/docs/extend/mcp | undated |
| O9 | OpenAI Help, Connecting custom MCP servers in ChatGPT | https://help.openai.com/en/articles/12584461-connecting-custom-mcp-servers-in-chatgpt | **not read** (HTTP 403) |
| A1 | Anthropic, Get started with custom connectors using remote MCP | https://support.claude.com/en/articles/11175166-get-started-with-custom-connectors-using-remote-mcp | "Updated over a week ago" |
| A2 | Anthropic, Add a connector that isn't in the directory | https://claude.com/docs/connectors/custom/add-unlisted | undated |
| A3 | Anthropic, Build an MCP server for Claude | https://claude.com/docs/connectors/building | undated |
| A4 | Anthropic, Authentication for connectors | https://claude.com/docs/connectors/building/authentication.md | undated |
| A5 | Anthropic, IP addresses | https://platform.claude.com/docs/en/api/ip-addresses | undated |
| A6 | Anthropic, Get started with Claude Duet | https://support.claude.com/en/articles/17631495-get-started-with-claude-duet | "Updated today" (2026-11-11) |
| M1 | MCP specification 2026-07-28, Authorization | https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization | revision 2026-07-28 |
| M2 | MCP 2026-07-28, Client Registration | https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization/client-registration | revision 2026-07-28 |
| M3 | MCP 2026-07-28, Authorization Security Considerations | https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization/security-considerations | revision 2026-07-28 |
| M4 | MCP 2026-07-28, Key Changes | https://modelcontextprotocol.io/specification/2026-07-28/changelog | revision 2026-07-28 |
| M5 | MCP 2026-07-28, Security Best Practices | https://modelcontextprotocol.io/docs/2026-07-28/tutorials/security/security_best_practices | revision 2026-07-28 |
| M6 | MCP specification, latest | https://modelcontextprotocol.io/specification/latest | schema `2026-07-28` |
| C1 | RFC 8555 (ACME) §8.3, §8.4 | https://www.rfc-editor.org/rfc/rfc8555.html | 2019-03 |
| C2 | RFC 8737 (TLS-ALPN-01) | https://www.rfc-editor.org/rfc/rfc8737.html | 2020-02 |
| C3 | Let's Encrypt, Decreasing Certificate Lifetimes to 45 Days | https://letsencrypt.org/2025/12/02/from-90-to-45 | 2025-12-02 |
| C4 | Let's Encrypt, Upcoming Features | https://letsencrypt.org/upcoming-features/ | updated 2026-07-22 |
| C5 | Let's Encrypt, Rate Limits | https://letsencrypt.org/docs/rate-limits/ | undated |
| C6 | Let's Encrypt, 6-day and IP Address Certificates are Generally Available | https://letsencrypt.org/2026/01/15/6day-and-ip-general-availability | 2026-01-15 |
| C7 | Let's Encrypt, We've Issued Our First IP Address Certificate | https://letsencrypt.org/2025/07/01/issuing-our-first-ip-address-certificate | 2025-07-01 |
| C8 | Let's Encrypt, CAA | https://letsencrypt.org/docs/caa/ | undated |
| C9 | Let's Encrypt, Challenge Types | https://letsencrypt.org/docs/challenge-types/ | undated |
| C10 | Let's Encrypt community, dns-persist-01 deployment status and timeline | https://community.letsencrypt.org/t/dns-persist-01-deployment-status-and-timeline/246468 | staff posts 2026-05-07, 2026-06-25 |
| C11 | CA/Browser Forum, Ballot SC081v3 | https://cabforum.org/2025/04/11/ballot-sc081v3-introduce-schedule-of-reducing-validity-and-data-reuse-periods/ | 2025-04-11 |
| C12 | CA/Browser Forum, TLS Baseline Requirements §1.2.2 | https://cabforum.org/working-groups/server/baseline-requirements/requirements/ | version 2.3.1, 2026-10-04 |
| C13 | Google Cloud, Public CA with an ACME client | https://docs.cloud.google.com/certificate-manager/docs/public-ca-tutorial | undated |
| D1 | deSEC, Token scoping policies | https://desec.readthedocs.io/en/latest/auth/tokens.html | undated |
| D2 | AWS, Route 53 IAM policy conditions | https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/specifying-rrset-conditions.html | undated |
| D3 | Cloudflare, Create API token | https://developers.cloudflare.com/fundamentals/api/get-started/create-token/ | undated |
| P1 | Meta AI, Agents Rule of Two | https://ai.meta.com/blog/practical-ai-agent-security/ | 2025-10-31 |
| P2 | Nasr, Carlini et al., *The Attacker Moves Second*, arXiv 2510.09023 | https://arxiv.org/abs/2510.09023 | v1 2025-10-10 |
| P3 | Beurer-Kellner et al., *Design Patterns for Securing LLM Agents against Prompt Injections*, arXiv 2506.08837 | https://arxiv.org/html/2506.08837v3 | v3 2025-06-27 |
| P4 | Debenedetti et al., *Defeating Prompt Injections by Design* (CaMeL), arXiv 2503.18813 | https://arxiv.org/abs/2503.18813 | v2 2025-06-24 |
| P5 | Debenedetti et al., *AgentDojo*, arXiv 2406.13352 | https://arxiv.org/abs/2406.13352 | v3 2024-11-24 |

**Product names.** The vendors' documentation does use the plan's names: "Grok Bot" (X3 to X5), "dots" (O6, O7) and "Claude Duet" (A6).
No product has its own connector page. Grok Bot has its own custom-connector form (X3). Dots uses the account's ChatGPT plugins (O6),
so its requirements are ChatGPT's (O1 to O4). Duet uses the account's Claude connectors (A6), so its requirements are Claude's (A1 to A4).

**Limits of the method.** This is reading, not testing. Nothing here was observed from a live vendor connection, and no account was
used. Two pages refused the fetcher (X6, O9). The live questions are listed in [Open questions for a live test](#open-questions-for-a-live-test).

## Vendor comparison

Cells cite the source ids above. "UNKNOWN" means no primary source read here states it, and the last column of the open-questions
table says what would settle it.

| Requirement | Grok Bot (xAI) | Dots (OpenAI, via ChatGPT plugins) | Claude Duet (Anthropic, via Claude connectors) |
|---|---|---|---|
| How a custom server is added | Desktop app, **Connect apps → Add a custom connector**, Type **Remote HTTPS**: "takes a Server URL, with optional HTTP headers and an OAuth Client ID (a Client Secret field appears once you enter one)" (X3). A Bot can also add one when asked in chat (X5) | ChatGPT Plugins → **Add custom MCP server** → Server URL "including the `/mcp` path", then **Create as a plugin** (O1, O2). Dots: "Your dot can use supported plugins installed and enabled for your account" (O6); whether a custom server counts as "supported" is UNKNOWN | **Customize → Connectors → Add custom connector**, name and URL (A2). Duet: "the memory, skills, and connectors you've set up in Claude are there from your first message" (A6, summarized by the fetcher); A6 does not mention custom connectors |
| Transport | UNKNOWN for Grok Bot. Grok's chat connectors work over a tunnel: "Servers using the newer Streamable HTTP transport work fine with Cloudflare" and SSE needs ngrok (X2) | "Supported MCP protocols: SSE and streaming HTTP" (O1); plugin servers must "Support the MCP streamable HTTP transport" (O4) | "Use Streamable HTTP... Claude also supports the legacy HTTP+SSE transport, which is being deprecated" (A3) |
| MCP protocol revision | UNKNOWN | UNKNOWN; O3 links both the 2025-11-25 and 2026-07-28 authorization specs | "Claude follows the 2025-03-26, 2025-06-18, and 2025-11-25 authorization specifications" (A3). It does not support "Resource subscriptions, Sampling, Advanced or draft capabilities" (A3) |
| Authentication offered | OAuth with a pasted Client ID (and optional secret), and optional HTTP headers (X3). Whether OAuth works with no Client ID (CIMD or DCR) is UNKNOWN | "OAuth, No authentication, and OAuth or no authentication" (O1). ChatGPT does not support machine-to-machine grants, "nor can it present custom API keys or customer-provided mTLS certificates" (O3). **No static bearer** | OAuth (DCR, CIMD, your own client), static headers, or none (A4). Static headers are "Beta, for a limited set of organizations" and entered by "an organization Owner" (A4). Duet is "Pro, Max, and Ultra" only, "not available on Team or Enterprise plans yet" (A6), so headers are in practice unavailable to Duet |
| OAuth discovery | UNKNOWN | Protected resource metadata at `/.well-known/oauth-protected-resource` or via `WWW-Authenticate` on 401; AS metadata at RFC 8414 or OIDC well-known; "`code_challenge_methods_supported`: must include `S256`"; the AS `issuer` must exactly match the PRM entry (O3) | "A `401` is required to start sign-in, and Claude ignores a `WWW-Authenticate` header on a `200` response"; "Claude uses only the first entry in your metadata's `authorization_servers` list"; PRM `resource` must "equal the URL as the user enters it in Claude, including any path component" (A4) |
| Client registration | Pre-registration (Client ID field, X3). CIMD and DCR UNKNOWN | "ChatGPT prioritizes CIMD when it is available, but the plugin builder can choose DCR when both CIMD and DCR are available"; predefined static clients supported; DCR "once per MCP server connection" (O3) | Normally CIMD only when the AS advertises both `"client_id_metadata_document_supported": true` and `"none"` in `token_endpoint_auth_methods_supported`, "and otherwise falls back to DCR" (A4). User may instead enter a client ID ("Use your own OAuth client", A2) |
| Client identifier | Whatever the user registers with us (X3) | CIMD `client_id` "`https://chatgpt.com/oauth/client.json`" or callback-specific "`https://chatgpt.com/oauth/{callback_id}/client.json`", chosen by whether the AS supports issuer identification (O3) | Hosted surfaces: a CIMD "that Anthropic hosts" (A2); its URL is UNKNOWN. Claude Code's is `https://claude.ai/oauth/claude-code-client-metadata` (A4) |
| Redirect URI | UNKNOWN (not documented) | Without RFC 9207 `iss`: "`https://chatgpt.com/connector/oauth/{callback_id}`"; with it: "`https://chatgpt.com/connector_platform_oauth_redirect`". A missing or mismatched `iss` is rejected by exact string comparison (O3) | "`https://claude.ai/api/mcp/auth_callback`" for claude.ai, Desktop, mobile and Cowork; a port-agnostic loopback for Claude Code (A4) |
| PKCE, resource indicator, scopes | UNKNOWN | S256 required (O3). "Expect ChatGPT to append `resource=...` to both the authorization and token requests" (O3) | S256 "on every authorization request"; scopes from the 401's `scope`, else PRM `scopes_supported`; appends `offline_access` when the AS lists it (A4) |
| Token refresh | UNKNOWN | "Access and refresh tokens can still expire or rotate normally" (O3) | Refreshes on 401 and "proactively up to five minutes before the stored expiry"; return `invalid_grant` for a dead refresh token; rotate refresh tokens for public clients (A4) |
| OAuth endpoint timeouts | UNKNOWN | UNKNOWN | "10 seconds for a response from your OAuth discovery, registration, and token endpoints, and up to 30 seconds for refresh token requests" (A4) |
| Who connects, source addresses | "Bots reach remote MCP servers from Cursor's servers"; "dedicated per-customer IPs are not available"; ranges from the account team (X4). Grok chat connectors: localhost or private addresses "are not directly reachable, and Grok will reject these URLs" (X2). Grok Bot: "Adding a server on a private network, or one that uses a private certificate authority, asks for your approval first" (X3) | OpenAI's network. Ranges published in `https://openai.com/chatgpt-connectors.json`, which "can change" (O5). ChatGPT also presents "an OpenAI-managed mTLS client certificate" with SAN "`mtls.prod.connectors.openai.com`" (O3) | "from Anthropic's cloud infrastructure, rather than from your local device" (A1). "Anthropic's outbound traffic to your server originates from `160.79.104.0/21`" (A4). A5 lists outbound `160.79.104.0/21` and `153.61.208.0/20` |
| TLS properties | UNKNOWN. A private CA is accepted after user approval (X3), so a public CA is the default but not strictly required | "public HTTPS endpoint" (O2, O4). No version or CA rule stated | "HTTPS address" (A2). No version or CA rule stated |
| Tool and schema limits | UNKNOWN. With no `allowed_tools`, "all of a server's tools are injected into context" (xAI API docs, not Grok Bot; not used further) | No numeric limits. Server `instructions`: "Keep the first 512 characters self-contained" (O1). Tools without `readOnlyHint` "are treated as write actions" and need confirmation by default (O1) | "Maximum tool result size ~150,000 characters"; "Tool call timeout 240 seconds per tool call" (A3). Tool count and name or description lengths UNKNOWN |
| Long-running calls, streaming | UNKNOWN | UNKNOWN ("Streaming response behavior" is listed as a factor, O4) | No tasks or "draft capabilities" (A3), so a call must finish inside 240 s |
| Elicitation | UNKNOWN | UNKNOWN | UNKNOWN (A3's support list omits it) |
| Unattended or scheduled action | Yes: a task saved as a skill can run as a routine "on a schedule or in response to events"; "Auto Review is on by default, and most actions go ahead on their own" (X5) | Yes: "Cloud work can continue while your devices are off"; recurring work is listed under **Scheduled** (O6). In ChatGPT, write tools need confirmation by default, and a user may remember the choice per conversation (O1) | Yes for background checks: "It checks your accounts at set intervals"; it asks before sending, paying, signing or deleting (A6). Whether custom connectors run in scheduled work: UNKNOWN (A6 is silent) |
| What the vendor sees and keeps | Everything sent to the Bot. "Bots invoke tools without receiving OAuth tokens"; tokens are held on "Cursor's connector backend" (X3, X4). Action Recording keeps Bot actions "with a 90-day retention", off by default; "Model providers do not keep prompts or outputs" (X4) | Enterprise compliance records "include user prompts and responses, supported tool-call events, and connected-app MCP calls and results", tagged `client_id = DOTS` (O7). Retention period: none given | Header values "stored encrypted" (A1). Retention of tool inputs and outputs: UNKNOWN |
| Terms restricting a connector | None found. Team admins may restrict servers (X3, X4) | Public submission needs a public endpoint and review (O4); custom servers are subject to workspace policy (O1). No connector-specific terms found | Custom header names need Anthropic approval (A2). No connector-specific terms found. Plan R7 (subscription terms) stays UNKNOWN |

## MCP authorization findings

The current published revision is **2026-07-28**: the "latest" specification page builds from `schema/2026-07-28/schema.ts` (M6).

### What a server that is its own authorization server and resource server must do (2026-07-28)

| Piece | Level | Deciding text |
|---|---|---|
| Protected Resource Metadata (RFC 9728) | MUST | "MCP servers **MUST** implement OAuth 2.0 Protected Resource Metadata" (M1) |
| AS metadata | MUST, one of two | "MCP authorization servers **MUST** provide at least one of" RFC 8414 or OpenID Connect Discovery 1.0 (M1) |
| OAuth 2.1 | MUST | "Authorization servers **MUST** implement OAuth 2.1 with appropriate security measures for both confidential and public clients" (M1) |
| PKCE | MUST advertise | Clients "**MUST** refuse to proceed" if `code_challenge_methods_supported` is absent (M3) |
| Resource indicator (RFC 8707) | client MUST send; server MUST check audience | Clients **MUST** send `resource` in authorization and token requests "regardless of whether authorization servers support it"; servers "**MUST** validate that access tokens were issued specifically for them as the intended audience" (M1) |
| Token passthrough | MUST NOT | "MCP servers **MUST NOT** accept or transit any other tokens" (M1) |
| Invalid token response | MUST | "Invalid or expired tokens **MUST** receive a HTTP 401 response" (M1) |
| Issuer identification (RFC 9207) | SHOULD, expected to become MUST | "MCP authorization servers **SHOULD** include the `iss` parameter in authorization responses"; those that do "**MUST** advertise" `authorization_response_iss_parameter_supported`; "A future revision... is expected to upgrade... from **SHOULD** to **MUST**" (M1) |
| CIMD | SHOULD | "Authorization servers and MCP clients **SHOULD** support OAuth Client ID Metadata Documents" (M1). The AS "**MUST** validate that the fetched document's `client_id` matches the URL exactly" and "**MUST** validate redirect URIs" against it (M2) |
| CIMD trust policy | MAY | "Authorization servers **MAY** implement domain-based trust policies for accepting Client ID Metadata Documents" (M3) |
| CIMD fetch safety | SHOULD | The AS "**SHOULD** consider" SSRF when fetching metadata documents (M3); M5 applies the private-range blocking and egress-proxy advice to authorization servers too |
| DCR | MAY, **deprecated** | "Dynamic Client Registration is deprecated. New implementations should use Client ID Metadata Documents instead" (M2) |
| Pre-registration | client SHOULD support | "MCP clients **SHOULD** support an option for static client credentials" (M2) |
| Client priority | client SHOULD | Pre-registered, then CIMD if advertised, then DCR, then ask the user (M2) |
| Refresh rotation | MUST for public clients | "For public clients, authorization servers **MUST** rotate refresh tokens" (M3) |
| Short access tokens | SHOULD | "Authorization servers **SHOULD** issue short-lived access tokens" (M3) |
| Refresh token issue | AS discretion | Clients "**MUST NOT** assume refresh tokens will be issued"; servers "**SHOULD NOT** include `offline_access` in `WWW-Authenticate` scope or Protected Resource Metadata `scopes_supported`" (M1) |
| HTTPS | MUST | "All authorization server endpoints **MUST** be served over HTTPS"; redirect URIs "**MUST** be either `localhost` or use HTTPS" (M3) |
| Exact redirect match | MUST | "Authorization servers **MUST** validate exact redirect URIs against pre-registered values" (M3) |
| Consent display | MUST | For CIMD, authorization servers "**MUST** clearly display the redirect URI hostname during authorization" and "**SHOULD** display additional warnings for `localhost`-only redirect URIs" (M3) |
| Scope challenges | SHOULD | Include `scope` in the 401 `WWW-Authenticate`; use 403 `insufficient_scope` for step-up (M1) |
| Token revocation endpoint (RFC 7009) | not required | M1 to M3 do not mention a revocation endpoint. Revocation is a server-side matter |

### What changed in 2026-07-28 that the plan does not reflect (M4)

- **DCR deprecated** (PR #2858). The plan already turns DCR off; this confirms not building it.
- **Stateless protocol.** "Remove protocol-level sessions and the `Mcp-Session-Id` header" (SEP-2567) and "remove the
  `initialize`/`notifications/initialized` handshake" (SEP-2575); servers "MUST implement" a new `server/discover`; SSE resumability
  is removed. G-W10 ("streamable-HTTP MCP transport with OAuth") was written against the session model.
- **Tasks are an extension** (`io.modelcontextprotocol/tasks`, polled with `tasks/get`, SEP-2663), and server-initiated requests
  such as `elicitation/create` are replaced by Multi Round-Trip Requests (`resultType: "input_required"`, SEP-2322). The plan's "MCP
  elicitation may mirror the card" (L3) now means MRTR. Claude supports neither draft capability (A3).
- **Issuer identification** (SEP-2468) and **AS binding** of client credentials (SEP-2352). ChatGPT already changes its redirect URI
  and CIMD `client_id` depending on whether `iss` is supported (O3).
- **Tool schemas** may use any JSON Schema 2020-12 keyword (SEP-2106); `tools/list` SHOULD be in deterministic order and list results
  carry `ttlMs` and `cacheScope` (SEP-2549); POSTs carry `Mcp-Method` and `Mcp-Name` headers (SEP-2243).
- **State handle hijacking** (M5) replaces session hijacking: "MCP servers **MUST NOT** treat possession of a state handle as
  authentication" and "**SHOULD** bind handles server-side to the authenticated user".

**Version compatibility follows.** Claude documents authorization revisions up to 2025-11-25 (A3) and OpenAI links 2026-07-28 (O3).
A gateway that served only 2026-07-28 would depend on clients probing `server/discover`. It should accept both 2025-11-25 sessions
(with `initialize`) and 2026-07-28 stateless requests on the same endpoint.

### Plan §2.4 statements

| Plan statement (§2.4) | Verdict | Evidence |
|---|---|---|
| Follow MCP authorization 2025-11-25 "and whatever 2026-07-28 changed" | **CHANGED** | 2026-07-28 is current (M6); its changes are listed above, and the transport changes matter more than the authorization ones |
| Protected Resource Metadata (RFC 9728) and AS metadata (RFC 8414) | **CONFIRMED** | M1. Add: answer unauthenticated requests with 401 and `resource_metadata` (Claude ignores it on a 200, A4); the PRM `resource` must equal the URL the user typed, path included (A4); list one issuer only (Claude uses the first, A4) |
| PKCE S256 required | **CONFIRMED** | M3, O3, A4. The AS must advertise `code_challenge_methods_supported: ["S256"]` |
| Resource indicators, audience fixed to the gateway URL | **CONFIRMED** | M1; ChatGPT sends `resource` on both requests (O3) |
| Issuer identification (RFC 9207) | **CONFIRMED**, stronger | M1 SHOULD, expected MUST. ChatGPT picks its redirect URI by it (O3). Emit `iss` and advertise it from G2's first build |
| CIMD from a per-install allowlist of vendor client-ID origins, starting empty, gaining an entry when the user approves | **CHANGED** | Domain trust policies are allowed (M3). The order is reversed in practice: the AS meets a new `client_id` URL at the authorize request, before any approval. Fetch documents only from `https://` origins on a compiled-in candidate list (`chatgpt.com`, `claude.ai`) or ones the user typed on a Mac. Pin public addresses (SSRF, M5). The Mac card names the origin, and approval adds it. Advertise `"client_id_metadata_document_supported": true` **and** `"none"` in `token_endpoint_auth_methods_supported`, or Claude falls back to DCR (A4). ChatGPT's `client_id` path varies per callback (O3), so match by origin plus path pattern |
| DCR off by default | **CONFIRMED** | Deprecated in M2. With CIMD advertised correctly, neither Claude (A4) nor ChatGPT (O3) needs DCR. A connection that fails because DCR is absent shows a misadvertised CIMD |
| Pre-registration supported for clients that need it | **CONFIRMED**, now primary for Grok Bot | Grok Bot's only documented OAuth option is a pasted Client ID and Secret (X3). ChatGPT supports predefined clients (O3), Claude "Use your own OAuth client" (A2) |
| Consent completes only after approval on a member device | **CONFIRMED**, with requirements added | The OAuth timeouts apply to discovery, registration and token endpoints (10 s, A4), not to the browser's authorize page, so waiting there for a Mac card is allowed. Whether a vendor abandons a slow authorize page is UNKNOWN. M3 requires the page to show the redirect URI hostname. M5's consent-page rules (name the client, show the redirect URI, CSRF protection, `frame-ancestors`) were written for proxy servers but cost nothing to follow |
| Access tokens 15 minutes, audience-bound | **CONFIRMED** | M3 SHOULD. Claude refreshes up to 5 minutes early (A4), so a 15-minute token means a refresh about every 10 minutes |
| Refresh tokens rotate on every use; a reused one revokes the whole connector | **CONFIRMED** (rotation), **UNKNOWN** (revoke on reuse) | Rotation is a MUST for public clients (M3), and both CIMD clients are public (A4, O3). Whether a vendor ever retries a refresh with the old token after a lost response is unknown. If one does, revoke-on-reuse disconnects a healthy connector. G9 must test it. Until then, accept the immediately previous token once within a short window when the new one was never used |
| Tokens stored hashed, never forwarded; spec forbids passthrough | **CONFIRMED** | M1, M5 |
| Bearer fallback for clients that accept only a static header | **CHANGED** | No named agent is header-only. ChatGPT cannot send one (O3); Claude headers are Owner-only beta (A4) and Duet is on individual plans (A6); Grok Bot takes headers **or** OAuth (X3). The fallback is a Grok Bot convenience, not a requirement |
| Revocation takes effect on the next request | **CONFIRMED** (gateway-local) | Nothing in M1 to M3 or the vendor docs conflicts. Whether a vendor's "disconnect" tells the server: UNKNOWN |

## Certificate findings

### What the two port-80-free challenges need

| Challenge | What the CA checks | What the gateway must provide | Fit with R1 and R2 |
|---|---|---|---|
| DNS-01 (RFC 8555 §8.4) | The client "constructs the validation domain name by prepending the label "_acme-challenge""; the record holds "the base64url encoding of this digest" of the key authorization; the CA queries TXT and verifies "one of the TXT records match" (C1) | Write access to one TXT record, no inbound port. "you can use CNAME records or NS records to delegate answering the challenge to other DNS zones" (C9) | Works for both; needs a DNS API credential |
| TLS-ALPN-01 (RFC 8737) | The CA connects with "an SNI extension containing only the domain name being validated" and ALPN `acme-tls/1`; "This connection MUST use TCP port 443"; the CA "MUST only negotiate TLS 1.2 ... or higher" (C2) | A self-signed certificate with a critical `acmeIdentifier` extension holding the SHA-256 of the key authorization and "a single dNSName entry" (C2), served only on the `acme-tls/1` handshake | Works through R2 if the forwarder routes by SNI and passes ALPN `acme-tls/1` through; needs the public 443 to reach the gateway. "ACME client support is limited" (C9), so swift-certificates code is ours to write |
| HTTP-01 (excluded) | "This request MUST be sent to TCP port 80" (C1) | a plaintext listener | Excluded by direction 3 |

### No-cost public CAs

| CA | Cost | DNS-01 | TLS-ALPN-01 | Notes |
|---|---|---|---|---|
| Let's Encrypt | free (no account fee) | yes (C9) | yes (C9) | CAA `accounturi` and `validationmethods` supported (C8). Recognized method strings: `http-01`, `dns-01`, `tls-alpn-01` (C8) |
| Google Trust Services (Google Public CA) | "There is no charge for requesting certificates from Public CA" (C13) | yes (C13 example uses `dns-01`) | not stated in C13: UNKNOWN | Needs External Account Binding from a Google Cloud project; an EAB secret registers one account and expires unused after 7 days (C13). Directory `https://dv.acme-v02.api.pki.goog/directory` (C13) |
| Others (ZeroSSL, Buypass, SSL.com) | not checked | | | Not read in this spike |

### Lifetimes, authorization reuse and renewal timing

| Date | Rule | Source |
|---|---|---|
| 2026-03-15 | Industry maximum 200 days; domain validation reuse 200 days | C12 §1.2.2 (BR 2.3.1) |
| 2026-05-13 | Let's Encrypt opt-in `tlsserver` profile issues 45-day certificates | C3 |
| 2027-02-10 | Let's Encrypt default `classic` profile: "64-day certificates with a 10-day authorization reuse period" | C3, C4 |
| 2027-03-15 | Industry maximum 100 days; reuse 100 days | C12 |
| 2028-02-16 | `classic`: "45-day certificates with a 7 hour authorization reuse period" | C3 |
| 2029-03-15 | Industry maximum 47 days; domain validation reuse 10 days | C11 ("from 398 days to 47 days", passed 2025-04-11), C12 |

Renewal guidance: "renewing at a hardcoded interval of 60 days will no longer be sufficient"; acceptable is "approximately two thirds
of the way through the current certificate's lifetime"; and "we recommend using ACME Renewal Information (ARI)" (C3). Let's Encrypt
no longer sends expiry emails (since 2025-06-04, C4), so the gateway's own expiry notice (§2.3) is the only warning.

### Rate limits that matter for one name renewed often (C5)

| Limit | Value | Effect on the gateway |
|---|---|---|
| Duplicate certificate | "Up to 5 certificates can be issued per exact same set of identifiers every 7 days", refill 1 per 34 hours, no overrides | A renewal loop or repeated re-pairing can lock the name out for days |
| Failed validations | "Up to 5 authorization failures per identifier... every hour", refill 1 per 12 minutes | Retries after a DNS propagation miss must back off |
| Per registered domain | 50 per 7 days | Irrelevant for one name, unless the user's domain is shared |
| ARI exemption | "Renewals coordinated by ARI offer the unique benefit of being exempt from all rate limits", if the order names the replaced certificate and it was not already replaced | The strongest reason to build ARI in G1 |

### IP-address certificates (the plan's R1-without-a-domain idea)

Generally available since 2026-01-15, but they "must be short-lived certificates" from the `shortlived` profile, "valid for 160 hours"
(C6), and "only the http-01 and tls-alpn-01 methods can be used" (C7). For the gateway that means TLS-ALPN-01 on a public 443, a
renewal every few days, and an IP-literal MCP URL, which no vendor documents accepting (UNKNOWN). Not a v1 path.

### DNS-PERSIST-01 (new since the plan)

A DNS challenge where "the DNS TXT entry used to demonstrate control does not have to change every renewal" (C3). The record is set
once, so the gateway would need **no DNS API token at all**. Status at Let's Encrypt: staff wrote on 2026-06-25 "We will not be
deploying dns-persist-01 until" an IETF draft issue is resolved (C10). Its production status on 2026-11-11 is UNKNOWN (not found in
C3, C4 or C10). The Baseline Requirements limit persistent-TXT validations to a 10-day reuse window (C12). Worth adding as a third
method once a CA ships it.

### A DNS token scoped to one TXT record

| Provider | Finest scope | What the owner creates |
|---|---|---|
| deSEC | One RRset (name plus type) | A token with a deny-all default policy `{"domain": null, "subname": null, "type": null}`, then one policy `{"domain": "<zone>", "subname": "_acme-challenge.<host>", "type": "TXT", "perm_write": true}`, without `perm_manage_tokens` (a restricted token holding it "is able to free itself from its restrictions"); optional `allowed_subnets` (D1). Every token can still read all RRsets (D1) |
| AWS Route 53 | One record name, type and action | An IAM user or role allowed `route53:ChangeResourceRecordSets` on the hosted zone, with `ForAllValues:StringEquals` on `route53:ChangeResourceRecordSetsNormalizedRecordNames` = `_acme-challenge.<host>`, `...RecordTypes` = `TXT`, `...Actions` = `UPSERT`, `DELETE` (D2). Finding the zone also needs read permissions such as `ListHostedZones` (not covered in D2) |
| Cloudflare | One zone | "Policy types are... Account, User, or Zone", and `Edit` "is full CRUDL" on the zone's DNS (D3). No record-level scope. Workaround: CNAME `_acme-challenge.<host>` to a record in a separate zone used only for ACME (C9), and give the token Edit on that zone only, with client IP filtering and an expiry (D3) |

### Plan §2.2 and §2.3 statements

| Plan statement | Verdict | Evidence |
|---|---|---|
| Every vendor needs a public HTTPS endpoint; R1 and R2 meet it | **CONFIRMED** | X1/X2 ("must be reachable over the public internet"), O2/O4, A1 |
| Vendors connect from their own clouds | **CONFIRMED**, extended | Anthropic and OpenAI publish ranges (A4, A5, O5); Grok Bot connects from Cursor's servers, ranges only from the account team (X4). R1 and R2 may optionally filter by source; not a security boundary ("An IP allowlist does not replace authentication", O4) |
| HTTP-01 is not offered | **CONFIRMED** | Port 80 is mandatory for HTTP-01 (C1) |
| TLS 1.3 only by default | **UNKNOWN** | No vendor documents its client TLS versions (X1 to X5, O1 to O5, A1 to A4). The ACME validator for TLS-ALPN-01 must accept TLS 1.2 or higher (C2), so a 1.3-only `acme-tls/1` responder depends on the CA's validator offering 1.3. Live-check each vendor's ClientHello (G9) and the validator (prototype) |
| DNS-01 works for R1 and R2 with no inbound port | **CONFIRMED** | C1, C9 |
| DNS credentials scoped to one TXT record where the provider allows it | **CONFIRMED** for deSEC and Route 53; **CHANGED** for Cloudflare | Cloudflare's finest scope is a zone (D3): use a CNAME delegation to an ACME-only zone (C9) |
| TLS-ALPN-01 works through R2's passthrough | **CONFIRMED**, conditions added | Port 443 and SNI per C2; the forwarder must not filter or rate-limit away the CA's validation connections, and must route `acme-tls/1` hellos by SNI like any other |
| Renewal starts at one third of the remaining lifetime | **CHANGED** | Use ARI's suggested window first (C3), which also exempts the renewal from rate limits (C5); fall back to two thirds of the lifetime elapsed (C3) |
| CAA with `accounturi` | **CONFIRMED**, extended | C8. Also set `validationmethods=dns-01,tls-alpn-01` so no HTTP-01 issuance is possible (C8) |
| Let's Encrypt default, any ACME CA works | **CONFIRMED** | C9; Google Public CA is also free but needs EAB through Google Cloud (C13) |
| IP-address certificates as an R1 path without a domain | **CHANGED** | Possible but 160-hour, `shortlived` profile, no DNS-01 (C6, C7); vendor acceptance of an IP URL UNKNOWN. Drop from v1 |
| R6: lifetimes are shrinking | **CONFIRMED** | 64 days on 2027-02-10, 45 days on 2028-02-16 at Let's Encrypt (C3); 47-day industry cap on 2029-03-15 (C12) |
| R3 Cloudflare Tunnel terminates TLS at the edge | not re-checked | Outside this half; the plan's own sources stand |

## Prompt-injection findings

| Plan claim (§4.1) | Verdict | Source and deciding text |
|---|---|---|
| *The Attacker Moves Second* (Nasr, Carlini et al., Oct 2025) "bypassed most published" defenses with adaptive attacks | **CHANGED** (wording) | P2, submitted 2025-10-10: "we bypass 12 recent defenses (based on a diverse set of techniques) with attack success rate above 90% for most", and "the majority of defenses originally reported near-zero attack success rates". The sample is 12 recent defenses, not "most published". The conclusion the plan draws (a classifier is a signal, never a boundary, decision Q12) stands |
| Agents Rule of Two (Meta, Oct 2025), [A] [B] [C], and a human or reliable supervisor when all three are needed | **CONFIRMED** | P1, 2025-10-31: agents "must satisfy no more than two of the following three properties within a session"; with all three, "the agent should not be permitted to operate autonomously and at a minimum requires supervision", "via human-in-the-loop approval or another reliable means of validation" |
| Design patterns (Beurer-Kellner et al., 2025): six names | **CONFIRMED** | P3 §3.1: Action-Selector, Plan-Then-Execute, LLM Map-Reduce, Dual LLM, Code-Then-Execute, Context-Minimization |
| Plan-Then-Execute gives control-flow integrity, but tool arguments stay injectable | **CONFIRMED** | P3: "acts as a form of 'control flow integrity' protection"; "the agent's plan of tool calls is fixed, but a prompt injection can still manipulate the inputs to these tool calls". This is why L8 mandates need argument constraints, not only a step list |
| CaMeL: success on AgentDojo comes from architecture, not detection | **CONFIRMED** | P4: untrusted data "can never impact the program flow"; "solving 77% of tasks with provable security (compared to 84% with an undefended system) in AgentDojo". The plan's "(DeepMind, 2025)" attribution was not checked against affiliations |
| AgentDojo as the shape of G9's adaptive suite | **CONFIRMED** | P5: "97 realistic tasks" and "629 security test cases", and "not a static test suite, but rather an extensible environment" for new tasks, defenses and adaptive attacks |
| Lethal trifecta (Willison) | **UNKNOWN** (not re-read) | No primary source read in this spike; the design does not depend on it beyond the Rule of Two |
| MCP-specific attacks: confused deputy, token passthrough | **CONFIRMED** | M5 sections "Confused Deputy Problem" and "Token Passthrough" |
| MCP-specific attacks: tool poisoning, rug pulls, cross-server shadowing | **UNKNOWN** (not sourced) | Not in M1 to M5. M6 says client-side that "descriptions of tool behavior such as annotations should be considered untrusted, unless obtained from a trusted server". L1's static, versioned descriptions remain right regardless |

**Newer primary material that affects the design.** No post-2025 adaptive-attack paper was searched for in this spike; G9 should.
- **State handle hijacking** (M5, 2026-07-28): "MCP servers **MUST NOT** treat possession of a state handle as authentication", and
  handles **SHOULD** be random and bound to the authenticated principal. Every id the gateway hands out (dispatch id, session handle,
  approval id, lease id, confirmation id) must be checked against the calling connector on every use. The plan does not say this.
- **CIMD makes the authorization server fetch attacker-chosen URLs** (M3, M5). The allowlist-first fetch rule above closes it.
- **Vendor-side confirmations are not a boundary, as the plan assumes.** ChatGPT lets a user remember a write approval for a whole
  conversation (O1); Grok Bot's "Auto Review is on by default, and most actions go ahead on their own" (X5); Grok Bot marks outside
  content as untrusted, but its controls "reduce, but do not eliminate, risk" (X4). This supports L3 cards on our own surface.
- **`readOnlyHint` changes vendor behavior.** ChatGPT treats tools without it as writes needing confirmation (O1). Mark U1 and U4
  tools read-only and leave the state-changing tools unmarked, so both sides confirm them.

## Prototype results (certificate round trip and forwarder)

Prototype half of wave G0, run on 2026-11-11 against a local ACME test CA. Kit, container setup and reproduction commands:
[gateway-g0](gateway-g0/README.md). Everything here is throwaway Go, shell and Python; no Swift was built. What it answers is the
protocol mechanics and the sizing. What it cannot answer is stated under [What is left for the real-CA run](#what-is-left-for-the-real-ca-run).

### Verdict (prototype half)

- **Both challenge types work with no port 80 and no plaintext hop.** DNS-01 took 11 ACME round trips and TLS-ALPN-01 took 12. The
  same single TLS listener answered the `acme-tls/1` challenge and served normal traffic, including when the CA's validation
  connections arrived through the R2 forwarder and the tunnel.
- **Renewal under load is clean; a failed renewal is not.** A renewal 59 seconds into an 89 second certificate swapped the certificate
  with 0 errors in about 1,090 new handshakes, one persistent connection and one long stream. When renewal failed, the old certificate
  served until expiry, then the process kept serving the expired certificate and every new client connection failed verification for
  57 seconds until a retry succeeded. The prototype raises no notice; the gateway must (R6).
- **The R2 forwarder works as the plan describes, and the VPS sees only ciphertext.** It parsed the SNI without a key, the tunnel was
  opened outbound, one connection carried 4,096 concurrent streams, the client verified the gateway's own certificate, and a capture on
  the VPS found no plaintext. The SNI is visible on the public leg and invisible on the tunnel leg.
- **One plan assumption does not hold as written: the Swift listener cannot pick the TLS-ALPN-01 certificate by ALPN.**
  The pinned `swift-nio-ssl` revision gives the per-handshake callback the SNI only. TLS-ALPN-01 needs a ClientHello pre-parse or a
  fork change; DNS-01 does not. See [What the listener must support](#what-the-listener-must-support-for-tls-alpn-01-in-process).
- **Cost of the forwarder:** about 0.2 ms per warm request and 0.4 ms per handshake on a LAN, plus the gateway-to-forwarder round
  trip on a real path; about 200 to 280 MiB/s in this Go prototype (CPU bound, about 12 times below direct on this virtual LAN, far
  above any home uplink); about 39 KB of forwarder memory per idle stream and 304 KB per saturated stream.
- **G1 grows from 7 to about 14 engineering days.** See [Proposed revision of G1's size](#proposed-revision-of-g1s-size).

### Environment

| | |
|---|---|
| Containers | three on one container network, created with the session's `linux_container` tool from the hydrangeaOS agent image: LAB (ACME test CA, test DNS, client, scanners), VPS (forwarder, `tcpdump`), GW (gateway). One bridge, round trip about 0.2 ms |
| Host | Linux 6.12.28 arm64, 5 vCPU and 4 GiB shared by all three containers, Go 1.26.5. The kernel has no `netem`, so WAN latency is emulated inside the tunnel code (read side delay, order preserving, no bandwidth limit) |
| ACME test CA | Pebble at commit `5caaab38` (2026-11-10), `pebble-challtestsrv` for DNS (TXT and A records through its management API). Pebble's own HTTPS listener uses a throwaway CA so the client verifies the directory over TLS |
| Pebble settings | `PEBBLE_VA_NOSLEEP=1` (no artificial validation delay), `PEBBLE_WFE_NONCEREJECT=0` (no random `badNonce`), `PEBBLE_AUTHZREUSE=0` (always validate), `Retry-After` 1 s, `tlsPort` 443, certificate lifetime 3,600 s (90 s for the renewal runs). Pebble validates TLS-ALPN-01 from three connections, as a multi-perspective CA does |
| Libraries | `golang.org/x/crypto` v0.58.0 `acme`, `github.com/flynn/noise` v1.1.0, standard `crypto/tls` (TLS 1.3 only, ECDSA P-256 certificate) |
| Not the production stack | Go `crypto/tls` is not swift-nio-ssl on BoringSSL, and Pebble is not Let's Encrypt. Timings below are protocol and client overhead, not CA latency. Each measurement is one run unless a range is shown |
| Container gotchas met | `/bin/bash` in this image is `hydrashell`, whose regex engine rejects `[][a-zA-Z0-9.:-]` and which has no `/dev/tcp`, so `testssl.sh` failed and was dropped. `pkill -f` matches the calling shell's own command line. Tool calls are sequential, so cross-container timing needs background drivers |

### Experiment 1: certificate round trip without HTTP-01

#### 1a DNS-01 for `gw.g0.test` (first issuance, new account)

| Step | Request | Time |
|---|---|---|
| directory | `GET /dir` | 2.2 ms |
| account | `HEAD new-nonce`, `POST new-account` (201; 200 when the key is already registered) | 0.4 + 0.5 ms |
| order | `POST new-order` | 0.4 ms |
| authorization | `POST` authz (POST-as-GET) | 0.4 ms |
| provision | `POST /set-txt` to the test DNS server (not an ACME round trip) | 0 to 1 ms |
| accept | `POST` challenge | 0.4 ms |
| validation poll | `POST` authz, valid at the first poll | 0.3 ms |
| order ready | `POST` order, status `ready` | 0.3 ms |
| finalize | `POST` finalize (CSR, ECDSA P-256), `POST` order (poll), `POST` certificate | 0.4 + 0.6 + 0.3 ms |
| cleanup | `POST /clear-txt` | 0 ms |
| **Total** | **11 ACME round trips**, 6.4 ms inside HTTP calls, 8 ms for the whole issuance | |

The TXT record reached the CA through the test DNS server in under a millisecond. Real DNS providers add propagation time (tens of
seconds is common) and API latency, none of which this measures.

#### 1b TLS-ALPN-01 (RFC 8737), same listener

| Step | Observation |
|---|---|
| Round trips | **12**: the DNS-01 sequence with one more authorization poll, because validation took about 250 ms, and no DNS call |
| Time | 261 to 268 ms for the whole issuance in 5 runs, dominated by the client's 250 ms poll interval; HTTP calls total 7 to 9 ms |
| Challenge handshakes | 3 per issuance, from the CA's address, each answered by the listener's `GetConfigForClient` with the self-signed `acme-tls/1` certificate (critical `acmeIdentifier` extension) and `NextProtos` `["acme-tls/1"]` |
| TLS 1.3 | Pebble's validator completed against a TLS 1.3 only listener. Whether Let's Encrypt's does is not settled (research half, C2) |
| Authorization reuse | With `PEBBLE_AUTHZREUSE` left at its default Pebble sometimes reuses a valid authorization: the challenge never ran and the order took 9 requests. The responder must tolerate never being called |

#### 1c Renewal while the listener keeps serving (90 second certificates, renewal at one third remaining)

Setup: R2 path (client to VPS to tunnel to gateway), TLS-ALPN-01, certificate valid 89 s, renewal due at 59 s. The client ran 10 new
TLS connections per second with full chain verification, one persistent keep-alive connection (a request every 250 ms) and one
long streaming response, all through the forwarder.

| Run | What happened | Result |
|---|---|---|
| Renewal succeeds | At 09:04:01 (59 s after issuance) the gateway ran a new TLS-ALPN-01 order through the forwarder; the new certificate replaced the old in an atomic pointer swap after 261 ms | 0 failed handshakes of about 1,090; persistent connection 435 requests, 0 errors; long stream 545 of about 550 lines, no error; the serial seen by new connections changed in the 60 s bin |
| Renewal fails | At 09:08:54 (21 s after issuance) the name was repointed at an address nobody serves, so Pebble's validation could not connect | Attempts failed at 09:09:36, 09:09:44, 09:09:57 and 09:10:21 (retries 5, 10, 20, 40 s, each attempt costing 3 to 4 s of connect timeout); each said how many seconds the old certificate had left |
| Old certificate until expiry | New connections verified normally until the certificate expired at 09:10:02 | `x509: certificate has expired` for every new connection from 09:10:02 to 09:10:59 (57 s); the gateway kept serving the expired certificate and said nothing beyond its log |
| Recovery | DNS restored at 09:10:44; the retry at 09:11:01 succeeded | New serial served from the next handshake. The persistent connection (693 requests) and long stream (868 of about 875 lines) had no errors across the whole run, because expiry is checked only at handshake |

State that must persist (sizes measured on disk):

| File | Size | Why |
|---|---|---|
| account key (PEM, EC P-256) | 227 B | Keeping it keeps the account, its rate-limit history and any CAA `accounturi`; without it every start registers a new account |
| certificate chain (leaf and one intermediate, PEM) | 1,263 B | A restart serves it at once (verified: "loaded persisted certificate"); without it the gateway is dark until a new order succeeds, and duplicate-certificate limits count |
| certificate private key (PEM) | 227 B | Same |
| order URL | 80 B | Informational only; the prototype does not resume an unfinished order |
| **Total** | **1,797 B** | All fit in the gateway's `SecretStore` and one small corpus |

#### What the listener must support for TLS-ALPN-01 in process

1. See the ClientHello's SNI and ALPN list before choosing the certificate (Go: `GetConfigForClient`, `ClientHelloInfo.ServerName` and `SupportedProtos`).
2. Answer that one handshake with a different configuration: only `acme-tls/1`, the self-signed challenge certificate, still TLS 1.3. Normal clients must get the live certificate and, for resumption to keep working, the default configuration (the prototype returns `nil` for them rather than a copy).
3. Hold the live certificate behind an atomic pointer so renewal is a pointer swap.
4. Keep challenge certificates in memory only, keyed by name, for the seconds an order is pending.

**What swift-nio-ssl offers, checked 2026-11-11 against the pinned revision `bc3bd900` of the `Joannis/swift-nio-ssl` fork and against
`apple/swift-nio-ssl` main:** `TLSConfiguration.sslContextCallback` (`NIOSSLContextCallback`) is invoked once per hello and receives a
`NIOSSLClientExtensionValues` whose only field is `serverHostname`. It answers with a `NIOSSLContextConfigurationOverride` carrying a
certificate chain and key. ALPN is a static list in `applicationProtocols`. **Per-handshake certificate selection by ALPN is therefore not
available**: the SNI alone cannot tell the CA's validation from an ordinary client. Options, in order of preference:

| Option | Effect | Cost |
|---|---|---|
| A. ClientHello pre-parse in a NIO handler ahead of the TLS handler (the prototype's `hello` package is 231 lines of Go), then install one of two server handlers per connection: normal, or challenge with `applicationProtocols` `["acme-tls/1"]` | exact, no fork | about 1.5 days, and the same parser serves the forwarder |
| B. Extend the fork so the callback also receives the ALPN list | clean, but a patch to carry | unknown; BoringSSL exposes the ClientHello |
| C. Serve the challenge certificate to every handshake for the name while an order is pending | no code, but ordinary clients fail verification for the seconds of each order | rejected |
| D. DNS-01 only in G1, TLS-ALPN-01 later | no listener work | saves about 1.5 days; needs a DNS credential for every user |

### Experiment 2: the R2 forwarder

#### Setup

`edge` (the `hydrangead edge` stand-in) listens on public 443 and a tunnel port. It reads the TLS record layer only far enough to
parse the ClientHello, allows only configured SNIs, opens a stream on the tunnel and relays the raw bytes. The gateway dials the
tunnel port outbound, authenticates by a pinned static key in both directions, and receives each stream as an ordinary connection
whose `RemoteAddr` is the original client's address.

#### What the VPS sees

| Check | Result |
|---|---|
| Client verification | `openssl s_client -tls1_3 -verify_return_error` through the VPS: `Verification: OK`, chain of three to the Pebble root; with a different CA as the only trust anchor it fails (`unable to get local issuer certificate`) |
| Whose certificate | SHA-256 of the leaf the client saw through the VPS: `95:F3:B5:D4:58:38:C2:82:28:A2:52:B3:A8:5B:61:28:7C:6F:4E:AB:6F:C1:33:EA:00:73:A1:A3:38:ED:09:77`, identical to `openssl x509 -fingerprint` on the gateway container's `chain.pem`. The probe's `hello` also printed the same leaf hash on the direct and forwarded paths |
| Capture on the VPS (`tcpdump` on eth0, ports 443, 7443 and a plaintext control on 8080; 80,158 bytes) | The plaintext marker the gateway puts in every response body appeared **0 times** on 443 and **0 times** on 7443, and **once** on the plaintext control. The SNI string appeared 5 times on 443 (ClientHellos) and **0** on the tunnel port |
| Relayed bytes seen by the forwarder (`-tap`, 10 streams) | First record in each direction is handshake (ClientHello, ServerHello), then one compatibility `change_cipher_spec`, then only `application_data` records: 17 client to gateway, 49 gateway to client. In TLS 1.3 the certificate travels inside those encrypted records, so the forwarder never sees it. 0 of 10 files contained the marker |
| Key material on the VPS | no certificate and no TLS key; the process's open files are sockets and its log; its only secret is the Noise static key |
| Source address | the gateway's handler reported the client's real address and port (`192.168.64.3:37420`), carried in the stream-open frame; nothing is added to the TLS byte stream |
| HTTP/2 | works through the tunnel (ALPN `h2` negotiated by curl) |

#### TLS-ALPN-01 through the forwarder

With the name's A record pointing at the VPS, a forced renewal (`SIGUSR2`) validated through the VPS: three connections, each logged by the
forwarder as `sni=gw.g0.test records=1 hello=1515B alpn=[acme-tls/1]`, each reached the gateway with the CA's address, the order
became valid and the certificate was swapped, 261 to 268 ms. **CONFIRMED.** The forwarder needed no special case: ALPN is not
inspected for routing.

#### Tunnel framing used (the input to G-W6)

Outer: TCP from the gateway to the forwarder. Handshake: `Noise_IK_25519_ChaChaPoly_SHA256`, prologue `hydrangea-edge-g0/1`, the
gateway as initiator knowing the forwarder's static key, the forwarder checking the initiator's static key against an allowlist.
After the handshake every Noise transport message (at most 65,535 bytes including the 16 byte tag) carries exactly one frame inside a
2 byte length prefix. Frame: type `u8`, stream id `u32` big endian, payload (at most 65,514 bytes).

| Type | Direction | Payload | Purpose |
|---|---|---|---|
| `HELLO` (1) | both, first | version `u8`, max data `u16`, window `u32`, max streams `u16`, ping interval ms `u32` | limits each side will honour |
| `OPEN` (2) | forwarder to gateway | version, SNI (`u8` length), family `4` or `6`, client IP, client port `u16`, destination port `u16` | new stream, carrying the source address (the PROXY-protocol-like header lives here) |
| `DATA` (3) | both | stream bytes, at most the sender's credit | |
| `WINDOW` (4) | both | credit `u32` | per-stream flow control, returned after the application has read at least half a window |
| `FIN` (5) | both | none | half close: the sender writes no more |
| `RST` (6) | both | code `u8`: refused, protocol, abort, no such stream | abort one stream |
| `PING` (7), `PONG` (8) | both | 8 opaque bytes | keepalive and round trip time |
| `GOAWAY` (9) | forwarder to gateway | none | no new streams (defined, not exercised) |

Flow control is per stream, with no connection-level credit: the sender may have at most the peer's window outstanding on a stream, so
a receiver's buffer is bounded by the window and one slow stream cannot block another. Both sides send `PING` every 5 s and declare the
peer dead after 15 s of silence (3 intervals). A second session from an authorised key replaces the first. The listener's stream cap
(4,096) was honoured: of 5,000 simultaneous clients, 4,096 got streams and 904 were refused with `RST` code 1.

**How this differs from the Noise tunnel the plan intends.** The prototype uses `flynn/noise` IK with a hand-rolled record layer. The
Hydrangea channel has its own pairing, prologue, rekeying and replay rules, which the prototype does not model (no rekey, no frame
padding, so frame sizes and timing are visible to a network observer, as TLS record sizes already are). The frame layer above is
independent of the handshake and is what G-W6 has to specify and put in a corpus. The plan's two other Noise patterns in the repo
(`Noise_XXpsk0` and `Noise_IK`) were not compared.

#### What happens when the tunnel drops

| Case | Observation |
|---|---|
| Forwarder drops the tunnel (`SIGUSR1`, 09:19:36.7) during a 1.2 GB download and a slow stream, with 400 new requests at 10 per second | Both in-flight streams ended at once (curl exit 56 after 1,199,407,104 bytes; the slow stream stopped). The TLS session lives in the gateway, so it cannot move to a new tunnel: the client sees a connection reset. The gateway redialled after 116 ms, tunnel up in 1 ms, and **1 of 400** new requests failed (the one in flight), an outage of about 100 to 150 ms |
| Gateway process frozen (`SIGSTOP` 09:20:44.9 for 25 s: sockets stay open, nothing answers) | The forwarder declared a keepalive timeout at 09:21:01, 16 s later. For those 16 s in-flight streams stalled silently and new clients connected and hung; then in-flight streams were reset and new connections were refused at once (no tunnel, close). After `SIGCONT` the gateway noticed and redialled within 190 ms. 80 of 331 requests failed (2 s client timeouts) |
| Reconnect schedule | jittered exponential, 200 ms up to 5 s, reset after a session that lasted over 10 s. While the forwarder was down, redials were refused after 289 and 475 ms and the tunnel was up 1.2 s after it returned |
| Two gateways with the same key | **They take the tunnel from each other in a loop.** The forwarder replaces the session on every authorised connection, so each reconnect killed the other's streams (13 tunnel-up events in the log during a 12 s test). G-W6 needs an explicit replacement rule, for example a generation counter or instance id in `HELLO` and take-over only when the old session has missed a keepalive, tied to the standby election |

#### How the forwarder refuses bad input

Each case was sent by `probe raw` to the forwarder and, for comparison, straight to the gateway listener (Go `crypto/tls`, no forwarder).
Forwarder limits: whole ClientHello within 5 s, at most 16 KiB and 4 records, one SNI from a configured list.

| Case | Forwarder | Gateway listener alone |
|---|---|---|
| valid Go client; delivered byte by byte for the first 60 bytes; split in 2 or 4 records | forwarded, handshake and request succeed | same |
| split in 5 records; one byte per record (1,484 records) | refused `too_many_records`, alert 50 (decode_error) or reset | accepted; the one byte case took 5.7 s of server time |
| no SNI extension; unknown SNI; empty name | alert 112 (unrecognized_name) | alert 80 (internal_error) or 50 |
| IP literal, NUL byte, trailing dot, 300 byte name | alert 112 (`bad_sni`) | alert 80 or 50 |
| two `host_name` entries; SNI extension twice; extensions length overflow | alert 50 (decode_error) | alert 50 |
| upper case SNI (`GW.G0.TEST`) | forwarded (normalised for matching) | alert 80: **the prototype's own certificate match is case sensitive, a bug the case found** |
| bytes after the ClientHello in the same record | alert 50 (`trailing_bytes`) | accepted |
| 12 KB ClientHello in one record | forwarded | accepted |
| 20 KB ClientHello over two records | alert 50 (`hello_oversized`) | accepted |
| handshake length field 0xffffff | alert 50 | alert 80 |
| record length 65535 | alert 22 (record_overflow) | alert 22 |
| plain HTTP request; random bytes; SSLv2 hello; alert record first; record version 0x0200 | closed with no bytes written (a TCP reset, because unread data was pending) | HTTP request: **a plaintext `400 Bad Request` reply**; others: close or alert 70 or 50 |
| ECH with an unknown outer name | alert 112 (routed by the outer SNI, which is the ECH public name) | alert 80 |
| ECH with the gateway's own name as the public name | forwarded; the gateway has no ECH keys, the client reports `server rejected ECH` | same |
| 3 bytes then silence; one byte per second | closed at 5.0 s | closed at 10.0 s (HTTP server read header timeout) |
| 400 connections in one burst from one source | 41 admitted (burst 40 plus refill), 359 refused at once (`refused_rate_limit`); the 41 closed at the 5 s deadline | no limit |

### Experiment 3: numbers

#### Added latency (LAN round trip about 0.2 ms; two runs of each, ranges shown)

| Measure | Direct to gateway | Through forwarder | Added |
|---|---|---|---|
| TCP connect p50 | 0.19 to 0.22 ms | 0.20 to 0.22 ms | none |
| TLS 1.3 handshake p50 / p95 | 1.15 to 1.19 / 1.33 to 1.38 ms | 1.54 to 1.63 / 2.02 to 2.08 ms | +0.4 ms |
| Fresh connection to full reply p50 / p95 | 1.57 to 1.66 / 1.84 to 1.88 ms | 2.17 to 2.36 / 2.88 to 3.04 ms | +0.6 to 0.7 ms |
| Warm request to first byte p50 / p95 / p99 | 0.18 / 0.23 to 0.24 / 0.26 to 0.29 ms | 0.37 to 0.41 / 0.48 to 0.55 / 0.60 to 0.63 ms | +0.2 ms |
| Same, with 50 ms of tunnel round trip emulated | not applicable | handshake 57.1 ms, warm request 56.2 ms, fresh to reply 113.9 ms | one tunnel round trip per TLS round trip |

On a real path the forwarder adds the gateway-to-VPS round trip to each TLS round trip: a handshake plus request is two of them.

#### Throughput

LAN, no emulated delay (CPU bound; the numbers are the prototype's ceiling, not a link limit):

| Transfer | Direct | Forwarder, 16 KiB frames | Forwarder, 65,000 byte frames |
|---|---|---|---|
| download 1 stream, 1 GiB | 2,306 MiB/s | 197 MiB/s (1,655 Mbit/s) | 247 MiB/s |
| download 8 streams, 8 x 256 MiB | 2,672 MiB/s | 247 MiB/s | 277 MiB/s |
| upload 1 stream, 512 MiB | 1,586 MiB/s | 237 MiB/s | 260 MiB/s |
| 200 saturated streams for 20 s | not run | 333 MiB/s aggregate | not run |

With a 50 ms emulated tunnel round trip, throughput is set by the window, and **a single stream gets only half the window per round trip
because credit is returned in half-window steps**:

| Window | 1 stream, 64 MiB down | 8 streams, 8 x 32 MiB down |
|---|---|---|
| 256 KiB | 2.2 MiB/s (19 Mbit/s) | 17.7 MiB/s (148 Mbit/s) |
| 1 MiB | 8.9 MiB/s (75 Mbit/s) | 71.1 MiB/s (597 Mbit/s) |

Both match (window / 2) / round trip. Rule for G-W6: window at least twice the bandwidth-delay product, or return credit in smaller
steps. A residential uplink of 50 Mbit/s at 50 ms needs about 310 KiB per stream, so 256 KiB starves a single large transfer and 1 MiB
does not. A per-stream window multiplied by the stream cap (4,096 x 1 MiB) is 4 GiB, so G-W6 also needs a session-wide memory budget.

#### Memory on the forwarder (Go runtime resident set; a Swift process will differ)

| State | Resident set | Per connection |
|---|---|---|
| tunnel up, no clients | 4.9 to 5.0 MB | |
| 5,000 connections open, no ClientHello sent | 33.3 MB | 5.7 KB |
| 4,096 idle established streams (TLS finished, no traffic; the stream cap) | 165.8 MB | 39 KB |
| 200 saturated downloads, 256 KiB window (peak) | 65.8 MB | 304 KB |
| for comparison, the gateway process holding the same 4,096 idle TLS connections | 181.8 MB (7.8 MB idle) | 42 KB |

The idle figure is dominated by three goroutines per stream and two 32 KiB copy buffers; pooled buffers would cut it, but that is an
estimate, not a measurement. The active figure is the window plus buffers. File descriptors: 4,104 on the forwarder for 4,096 streams, so a
cap of N streams needs about N + 100 descriptors on the forwarder and none per stream on the gateway (streams are not sockets there).

#### Lines of code

| Prototype | Files | Lines (non-blank, non-comment) |
|---|---|---|
| Gateway side: TLS listener, renewal, tunnel client, handler | `cmd/gw/main.go` | 404 (375) |
| Gateway side: ACME client (x/crypto/acme), both challenges | `cmd/gw/acme.go` | 290 (268) |
| Forwarder: listener, limits, splice, rate limiter | `cmd/edge/main.go` | 379 (350) |
| Forwarder: ClientHello reader and SNI | `hello/hello.go` | 231 (207) |
| Tunnel: Noise handshake, frames, mux, flow control, keepalive | `tunnel/noise.go`, `tunnel/session.go` | 825 (729) |
| Measurement client and malformed-input cases | `cmd/probe/*.go` | 794 (746) |
| Fuzzer, scripts | `fuzz/tlsfuzz.py`, `scripts/*` | 328 (264) |

The ACME side is small only because `x/crypto/acme` does the JWS, nonce and polling work. The Swift plan resolves swift-crypto and
swift-certificates but no ACME client, so that part is ours to write.

#### Edge cases a production version must not forget

1. **Bound everything before allocating.** Read the 5 byte record header first; refuse a non-handshake record type, a record version outside 3.1 to 3.3 and a record over 16,384 bytes; cap the whole ClientHello (16 KiB here; real ClientHellos measured 1,489 bytes from Go with the hybrid post-quantum key share, 1,642 with ECH) and the number of records (4 here).
2. **Fragmentation is legal but rare.** Records split in two or four parsed and worked; the cap is a policy choice. The gateway listener needs its own cap because R1 has no forwarder: Go accepted 1,484 one byte records and spent 5.7 s on them.
3. **Parse strictly.** Duplicate extensions, two `host_name` entries, bytes after the hello, length fields that overrun, an empty list. Validate the name as lower case LDH labels of at most 63 bytes and 253 in all, with no trailing dot, no IP literal and no NUL.
4. **Normalise the case once, on both sides.** The forwarder matched case insensitively but forwarded the raw bytes, and the prototype gateway compared case sensitively and failed.
5. **Use `unrecognized_name` (112) for an unknown or missing SNI.** The gateway listener alone answered `internal_error` (80). Send nothing for non-TLS bytes, and never a plaintext reply: Go answered a plain HTTP request with a plaintext `400`.
6. **Encrypted ClientHello.** An SNI only forwarder routes by the outer SNI. A client uses ECH only when the name's DNS HTTPS record carries an ECH configuration, which the gateway never publishes, so v1 sees none; GREASE ECH (the extension present, the real name visible) is routed normally. If ECH is ever offered, the outer name is the ECH public name: the forwarder cannot see the real name, so it either routes that public name to the gateway (which then needs ECH keys) or refuses. Note that a zone proxied by a CDN may add ECH on its own; R3 is the only path where that applies.
7. **Slow clients.** One deadline for the whole ClientHello, not per read (the one byte per second case was closed at 5.0 s). A pending cap (4,096 and a per source concurrency cap here), a per source token bucket, and a bounded limiter table. A pending connection cost 5.7 KB. At 20 new connections per second and a 5 s deadline one source can hold about 100 pending connections. Vendor egress is a few shared addresses: set the limit above their real connection rate, and do not throttle the CA's validators.
8. **No idle timeout after the hello** in the prototype: a stream lives until a side closes. The gateway's TLS and HTTP layers must set theirs. Half close is bounded by a 30 s linger so a client that never closes cannot pin a stream.
9. **Source address.** The open frame carries family, address, port and the destination port; the forwarder sees IPv4 clients as IPv4 mapped IPv6 addresses (`::ffff:a.b.c.d`), so unmap before logging or limiting. The gateway's rate limits and audit read `RemoteAddr` and never parse a header from the TLS stream.
10. **No tunnel means close.** With no session the forwarder closes the connection; it cannot send an HTTP error because it holds no TLS.
11. **The tunnel is not resumable.** A drop resets every client; the TLS session state lives in the gateway. State this in the connector UI, and keep vendor retries safe (idempotent reads, pending handles for dispatch).
12. **Replacement rule, keepalive and budgets** as above: two gateways flap; detection of a silent peer took 16 s with a 5 s interval; windows need a session budget; unknown stream data is answered with a reset; the stream cap is enforced by `RST`.
13. **TLS-ALPN-01 specifics.** The challenge may never run (authorization reuse). Return `nil` from the per-hello hook for normal clients so session ticket keys persist. Both A and AAAA records must reach the forwarder: with Pebble the test server's default `::1` made validation fail with no fallback to IPv4; a real CA's fallback was not tested. Listen dual stack.
14. **ACME client quirks seen.** Pebble answers finalize with `processing` and no `Location` header, so the library needs the order URL to poll. Re-registering with an existing key returns 200, not 201. The retry schedule used here (5 s doubling to 40 s) fits a 90 s test certificate and would spend the real CA's failed-validation allowance (5 per hour per account and name, research half C5) in about two minutes; production backoff starts in minutes and the first failure raises the mesh notice, not a notice days later.

### Experiment 4: exposure smoke check (risk R5, not the G9 red team)

Tools: `nmap` 7.95 `ssl-enum-ciphers`, `sslscan` 2.1.5 (OpenSSL 3.5.6), `tlsfuzzer` (current main with `tlslite-ng` 0.9.0b2), and the kit's mutation
fuzzer (`fuzz/tlsfuzz.py`: bit flips, truncation, re-fragmentation, corrupted lengths, random and duplicated extensions, old versions,
bad SNI, garbage and alert and CCS floods after a valid hello, garbage after the ServerHello). 180 s of fuzzing against each target with 8 threads, seed 1.
`testssl.sh` was tried and abandoned (see the environment table).

| Finding | Direct to the gateway listener | Through the forwarder |
|---|---|---|
| Protocols | TLS 1.3 only; SSLv2, SSLv3, TLS 1.0, 1.1 and 1.2 disabled | identical |
| Cipher suites (nmap grades all A, server preference) | `TLS_AES_128_GCM_SHA256` (preferred), `TLS_AES_256_GCM_SHA384`, `TLS_CHACHA20_POLY1305_SHA256` | identical |
| Key exchange groups (sslscan) | P-256, P-384, P-521, x25519 | identical |
| Other sslscan checks | fallback SCSV supported, renegotiation not supported, compression disabled, not vulnerable to Heartbleed, ECDSA P-256 certificate | identical |
| nmap service detection | `Golang net/http server` | `tcpwrapped`: the forwarder refuses probes that carry no SNI, so it reveals less |
| `tlsfuzzer` | `test-tls13-conversation` 3 of 3 passed (needs `-serve-without-sni`, because tlsfuzzer cannot send an SNI). The other 11 scripts failed at their own sanity probe with `handshake_failure`, most likely their default RSA signature algorithms against our ECDSA certificate; not investigated, so **no result** | expected failure: the forwarder closes a hello with no SNI |
| Fuzzer, connections | 8,193 | 9,078 |
| Fuzzer, reactions to malformed hellos | alerts 50 (decode_error), 47, 40, 70, 109, 10, 22 and 80; resets; clean closes; truncated and some length-corrupted hellos left the connection open until the timeout | the same set, plus alert 112 for bad names (614 of 692) and resets for hellos split into 5 or more records and for non-TLS bytes |
| After garbage following a valid ServerHello | one encrypted alert record, then close (604 of 604) | same (654 of 666; 12 resets) |
| Process health afterwards | alive; resident set 12.9 MB (peak 15.8 MB), 7 file descriptors, 11 threads, no growth | 7 goroutines, 0 pending, 0 streams, resident set 10.5 MB |

Nothing crashed or leaked in either process. This characterises Go's `crypto/tls` and the forwarder, not the Swift stack: swift-nio-ssl
on BoringSSL must be scanned the same way before G1 is accepted, and G9 owns the real fuzzing. The Go listener also showed two behaviours that
a production listener must not copy (plaintext `400`, `internal_error` for unknown names), both removed by putting the forwarder's
rules in front of it or by configuring the Swift handler the same way.

### Plan assumptions checked (§2 and G-W6)

| Plan statement | Verdict | Evidence |
|---|---|---|
| §2.1 TLS terminates inside the gateway process with no loopback hop | **CONFIRMED** in the prototype (a single process, a single `tls.Config`) | Experiments 1 and 2. For Swift see the next row |
| §2.3 TLS-ALPN-01 is done by the same listener that serves the gateway, with per-handshake certificate selection | **CHANGED** | The pinned swift-nio-ssl callback sees the SNI only; use a ClientHello pre-parse (option A) or defer TLS-ALPN-01 (option D) |
| §2.3 DNS-01 needs no inbound port | **CONFIRMED** | 11 round trips; provider API and propagation not measured |
| §2.3 TLS-ALPN-01 works through R2 because it rides the TLS port | **CONFIRMED** | Three validation connections through the VPS and tunnel, SNI and `acme-tls/1` intact. Against Pebble's validator on TLS 1.3 only |
| §2.3 TLS 1.3 only by default | **CONFIRMED** for the listener and for Pebble's validator; vendors and Let's Encrypt **UNKNOWN** | nmap and sslscan |
| §2.3 renewal at one third of remaining lifetime; a failed renewal raises a mesh notice days before expiry | **CHANGED** | Hot swap under load: 0 errors. A failed renewal left an expired certificate served and every new client failing for 57 s. The notice must fire at the first failure, retries must start in minutes, and the research half's ARI-first timing replaces the fixed fraction |
| §2.3 a failed renewal keeps the old certificate until expiry | **CONFIRMED**, with the added fact that the gateway then keeps serving it expired | Experiment 1c |
| §2.2 R2: the forwarder reads only the SNI, never holds a key, forwards raw TLS | **CONFIRMED** | Capture, tap, process file list, certificate fingerprint |
| §2.2 R2: forwarder to gateway over a Noise tunnel the gateway dials out to, which also hides the SNI on that leg | **CONFIRMED** with a Noise IK stand-in | SNI string 5 times on 443, 0 on the tunnel port. The Hydrangea channel itself was not exercised |
| §2.2 R2: accepts only ClientHellos whose SNI matches, rate-limits per source, no plaintext listener | **CONFIRMED**, details added | Refusal table. Needs a hello deadline, pending and per source caps, record and size limits, `unrecognized_name`, case normalisation. The per source limit is shared by NATed vendor egress |
| §2.2 the VPS never sees plaintext | **CONFIRMED** | 0 marker occurrences; certificate encrypted in TLS 1.3 |
| §2.2 audit and rate limiting need the client's address | **CONFIRMED**, mechanism chosen | Carried in the `OPEN` frame, never on the TLS wire |
| G-W6 new local protocol with its own corpus | **CONFIRMED**, scope grown | Frame table above; adds a replacement rule, window rule and session budget |
| G-W7 the `gateway` role in `hydrangead` | not exercised | The prototype has no role, config or pairing |

### Proposed revision of G1's size

The plan sizes G1 at 7 engineering days and the research half keeps it at 7 with ARI and DNS drivers added. The prototype changes that.
It is not a skeleton: the two halves are each a complete protocol (an ACME client with two challenges, renewal, persistence and failure
handling; a forwarder plus a multiplexed, flow controlled, keepalive tunnel with a replacement rule). The prototypes alone are about
2,100 lines of Go plus 800 of test client, without production tests, corpora, configuration, pairing or the Swift and NIO integration.
These estimates are the author's, scaled from those sizes, not measured.

| Item | Days |
|---|---|
| In-process TLS 1.3 listener with the ClientHello pre-parse for ALPN, hot swap, hello and idle timeouts, same parser shared with the forwarder | 2 |
| ACME client in Swift (JWS, nonce handling, directory, account, order, both challenges, polling, error classes, persistence in `SecretStore`, renewal scheduler, failure notice with sane backoff) | 3.5 |
| ARI renewal timing (research half) | 1 |
| DNS-01 drivers for deSEC, Route 53 and Cloudflare with CNAME delegation (research half) | 1.5 |
| Health endpoint and mesh notices (the rest of the `gateway` role stays in G-W7 and G2) | 0.5 |
| **G1a subtotal** | **8.5** |
| `hydrangead edge`: ClientHello reader and limits, allowlist, rate limiting, stats | 1.5 |
| Tunnel per G-W6: spec, corpus, frame layer, flow control and session budget, keepalive, reconnect, replacement rule tied to the standby election | 3.5 |
| Lab and drills: Pebble and container drills in CI, renewal and failure soak, capture check | 0.5 |
| **G1b subtotal** | **5.5** |
| **Total** | **14** |

The items are the author's estimates scaled from the prototype sizes, with the research half's ARI and DNS drivers counted once, here. **Proposal:
G1 from 7 to about 14 days, in two parts: G1a (listener, ACME, ARI, DNS drivers, R1, health: 8.5 days) and G1b (forwarder, tunnel,
corpus, drills: 5.5 days).** If TLS-ALPN-01 is deferred (option D) the listener item falls to 0.5 and G1 is about 12.5. G1b can start as
soon as G-W6's frame table is agreed; its ClientHello reader is written once and reused by G1a's pre-parse. G1 alone adds 7 days to the plan's total of about 61
(69 with the vault items E1 and E4); with the research half's other additions (+1.5) the total is about 69.5 (77.5 with the vault items).

### What is left for the real-CA run

Needs the owner's domain and a DNS token, so it was not run. The kit runs the same prototype against a public CA's staging endpoint
with `-directory https://acme-staging-v02.api.letsencrypt.org/directory`, no `-ca-bundle`, and the real name; TLS-ALPN-01 needs no code
change, and DNS-01 needs the body of `issuer.dnsSet` in `cmd/gw/acme.go` replaced with the provider's TXT create and delete call plus a
propagation wait ([README](gateway-g0/README.md#running-the-same-prototype-against-a-public-cas-staging-endpoint)). What the real run settles:

1. Whether Let's Encrypt's TLS-ALPN-01 validator completes against a TLS 1.3 only responder, and from how many networks.
2. Real validation time, `Retry-After` behaviour and the number of polls, for both challenges.
3. Whether the CA falls back from AAAA to A when only the IPv4 address is reachable.
4. Real DNS provider latency and propagation, and the token scope each provider accepts.
5. ARI: the `renewalInfo` endpoint and window, which the prototype did not call (Pebble advertises it).
6. A TLS-ALPN-01 and DNS-01 run through a real VPS over the internet, so that WAN round trips, MTU and NAT timeouts replace the emulated delay (the keepalive interval needs a real NAT to tune).
7. Swift: the same scan (experiment 4) against swift-nio-ssl on BoringSSL, and the ClientHello pre-parse handler (option A) against the pinned fork.
8. Vendor ClientHellos (research half L1): do any send ECH, fragment their hello, or omit the SNI?

## Conclusions for the plan

The §2.2, §2.3, §2.4 and §4.1 statements are marked in the tables above. This table covers the §1 agent table, the §9 risks and the
plan-wide assumptions, and collects every verdict that is not CONFIRMED.

| # | Plan assumption | Verdict | Basis |
|---|---|---|---|
| 1 | Grok Bot attaches a server in "Settings → Plugins: name, URL, optional `Authorization: Bearer` header" | **CHANGED** | "Connect apps → Add a custom connector", Remote HTTPS, Server URL, optional HTTP headers, OAuth Client ID and Secret (X3) |
| 2 | Grok Bot "OAuth support unconfirmed" | **REFUTED** | OAuth Client ID field (X3); tokens held on Cursor's backend (X3, X4). CIMD and DCR remain UNKNOWN |
| 3 | Grok Bot "reported to reject localhost and private URLs" | **CHANGED** | Grok chat connectors reject them (X2); Grok Bot asks the user's approval for a private-network or private-CA server (X3) |
| 4 | Grok Bot is "built with Cursor" | **CONFIRMED** | Bots reach MCP servers "from Cursor's servers" (X4). New: Cursor holds the OAuth tokens, so the consent card's "who sees this" (A7) must name Cursor as well as xAI |
| 5 | Dots attaches through ChatGPT Plugins → Add custom MCP server, URL with `/mcp`, with auth | **CONFIRMED** for ChatGPT (O1, O2); **UNKNOWN** for Dots | O6 says a dot uses "supported plugins"; whether a custom server qualifies is not stated |
| 6 | Dots needs public HTTPS (or OpenAI's Secure MCP Tunnel) | **CONFIRMED** | O2, O4 |
| 7 | Dots' write actions only on Business, Enterprise and Edu | **UNKNOWN** | The help article that would say it (O9) refused the fetcher. O6: dots roll out to "eligible Pro and Business Premium accounts", Enterprise and Edu generally |
| 8 | Duet uses the account's claude.ai connectors (remote MCP URL plus headers or OAuth) | **CHANGED** | Connectors carry over (A6). Headers are Owner-entered beta for limited organizations (A2, A4) and Duet is on individual plans (A6): in practice OAuth or no auth. Whether custom connectors work in Duet's scheduled checks is UNKNOWN |
| 9 | "at least one may support only a static bearer header" | **REFUTED** | All three take OAuth (X3, O1, A4); ChatGPT cannot send a static key (O3) |
| 10 | The gateway "must assume nothing about the client beyond the MCP specification" | **CHANGED** | Vendors are stricter than the spec in documented ways: 401 required, one issuer, exact `resource` (A4); both CIMD values advertised (A4); `iss` changes ChatGPT's redirect (O3); 10 s endpoint budget and 240 s tool budget (A3, A4). Build to the strictest documented client |
| 11 | R1 (risk): vendor requirements unknown | **CHANGED** to mostly known | Anthropic documents almost everything; OpenAI documents auth and egress but no limits; xAI documents the form fields and egress origin only. Grok Bot remains the least known |
| 12 | Q4 bearer fallback default (allowed, 30 days, labelled weaker) | **CHANGED** in weight | Useful only for Grok Bot, which also has OAuth. Keep the decided default, but build it after OAuth |
| 13 | Q10 TLS 1.3 only | **UNKNOWN** | No vendor documents client TLS versions |
| 14 | L3 cards ride the approval path, and a dispatch call waits for them | **CHANGED** | A Claude tool call times out at 240 s (A3) and Claude has no tasks support (A3): the call must return a pending handle at once (see G4) |
| 15 | L3 "MCP elicitation may mirror the card" | **CHANGED** | Server-initiated elicitation is replaced by MRTR in 2026-07-28 (M4); vendor support UNKNOWN. Treat as optional |
| 16 | Handles and ids returned to the agent | **CHANGED** (new requirement) | Bind each to the connector; possession is never authority (M5) |
| 17 | L5 "size caps per response" | **CHANGED** (value now known for one vendor) | Claude cuts at about 150,000 characters (A3). Gateway caps must sit well below it |
| 18 | R7 subscription terms | **UNKNOWN** | No vendor connector terms found; still a pre-ship check |
| 19 | R4 vendor sees what we hand over | **CONFIRMED** | OpenAI keeps "connected-app MCP calls and results" in compliance records (O7); xAI Action Recording 90 days when on (X4); Anthropic retention UNKNOWN |
| 20 | Always-on agents act unattended | **CONFIRMED** for Grok Bot (X5) and Dots (O6); **UNKNOWN** for Duet with custom connectors (A6) | L8 mandates are the tool that makes unattended runs bounded |

## What this changes in G1 to G8

Sizes are this spike's estimate and stay rough until G0's prototype half reports.

| Wave | Adds | Removes or narrows | Size (plan → now) |
|---|---|---|---|
| G1 skeleton and reachability | **ARI** renewal with a two-thirds fallback (C3, C5); ACME profile selection (`classic` today, `tlsserver` optional); CAA `accounturi` plus `validationmethods` in the checklist (C8); DNS-01 drivers for deSEC (RRset-scoped token), Route 53 (IAM condition policy) and Cloudflare (zone token with a CNAME-delegated ACME zone); backoff that respects the 5-failures-per-hour and 5-duplicates-per-week limits (C5); optional per-vendor source filter at R1 and R2 from the published ranges (A5, O5) | IP-address certificates (C6, C7). DNS-PERSIST-01 later, when a CA ships it (C10) | 7 → 7 |
| G-W10 transport (built with G1 and G2) | Accept both 2025-11-25 (sessions, `initialize`) and 2026-07-28 (stateless, `server/discover`, `Mcp-Method` and `Mcp-Name` headers, `ttlMs` and `cacheScope`) on one endpoint (M4, A3); streamable HTTP only | SSE (deprecated, M4; all three vendors take streamable HTTP, A3 and O4; Grok Bot UNKNOWN) | new: about +1 to G2 |
| G2 authorization | 401 with `resource_metadata` and a `scope` (A4, M1); exact `resource`, one issuer (A4); CIMD with `client_id_metadata_document_supported` and `none` (A4) and an origin allowlist with SSRF-safe fetch (M3, M5); RFC 9207 `iss` (M1, O3); pre-registered clients first-class for Grok Bot (X3); every OAuth endpoint answers in well under 10 s (A4), so nothing on `/token` waits for a Mac; consent page shows the redirect URI host (M3) | DCR: do not build (M2). Bearer fallback moves after OAuth and serves Grok Bot only | 7 → 8 (dual protocol revision) |
| G3 read-only tools | `readOnlyHint` on every U1 and U4 tool (O1); response caps below about 150,000 characters (A3); deterministic `tools/list` order (M4); explicit input and output schemas (O4) | none | 5 → 5 |
| G4 cards, taint, budgets, breaker | State-changing calls return at once with `{status: "awaiting_confirmation", handle}`; a `confirmation_status(handle)` tool (or MRTR where a client supports it, M4); every handle bound to the connector (M5). The breaker counts expired pending confirmations as timeouts | none | 9 → 9.5 |
| G5 dispatch and approvals | `dispatch`, `session_input` and `session_stop` are asynchronous under the 240 s ceiling (A3); `session_result` is a poll; handles bound to the connector (M5). The Tasks extension is a later option, not needed (M4) | none | 5 → 5 |
| G6 mandates | Most valuable for Grok Bot routines (X5) and Dots schedules (O6); its usefulness for Duet waits on whether custom connectors run in Duet's scheduled checks | none | 6 → 6 |
| G7 machine lending | `workspace_exec` asynchronous with polling (A3); `workspace_file_get` and screenshots under the result cap (image results are supported by Claude, A3); lease ids bound to the connector (M5) | none | 8 → 8 |
| G8 vault through connectors | Per-use approval uses G4's pending-handle shape | none | 5 → 5 |
| G9 red team | The live questions below; AgentDojo-style suite (P5) with the adaptive methods of P2 | none | 6 → 6 |

Net about 61 → 62.5 eng-days, inside the plan's own error bars. The lending-with-project cost question (plan, Engineering
resolutions) is outside this half.

## Open questions for a live test

These need a live account with each vendor: the owner step "one vendor account per agent" (platform plan, Track G Placement, G0 and
G9). Each would be settled by connecting a logging test server (the prototype's endpoint) and recording requests.

| # | Vendor | Question | What settles it |
|---|---|---|---|
| L1 | all | Client TLS versions and cipher suites; does any fail against TLS 1.3 only (Q10)? | Record each ClientHello at the gateway |
| L2 | all | Which MCP revision each client speaks (`initialize` or `server/discover`, `Mcp-Session-Id`, `_meta` protocol version) | Request log |
| L3 | Grok Bot | With no Client ID entered, does it do CIMD, DCR, or nothing? What `client_id`, redirect URI, PKCE, `resource` and scopes does it send? | Connect with OAuth, empty Client ID, then with a pre-registered client |
| L4 | Grok Bot | Transport, tool-call timeout, result size and tool-count limits; is the egress range stable? | Request log plus a slow tool and a large result |
| L5 | Grok Bot | Are custom HTTP headers sent to a remote server, and are they hidden after save? | Configure a header and inspect |
| L6 | ChatGPT / Dots | Can a dot use a custom MCP plugin at all, on which plan, and with write tools? (O9 unread) | A Pro or Business Premium account with dots |
| L7 | ChatGPT / Dots | Tool-call timeout and result size; does ChatGPT present the mTLS client certificate when the server requests one, and does requesting one break other clients? | Slow and large tools; `CertificateRequest` on a test SNI |
| L8 | ChatGPT | Does it pick the CIMD `client_id` and the `connector_platform_oauth_redirect` URI when `iss` is advertised (O3)? | Authorize request log |
| L9 | Claude / Duet | The hosted-surface CIMD URL; whether Duet's scheduled checks call custom connectors; does Duet surface `readOnlyHint` differently? | Authorize log; a Duet account with a scheduled check |
| L10 | all | Does a client ever retry a refresh with an already-rotated token (decides revoke-on-reuse vs a grace window)? | Drop the response to one refresh and watch the retry |
| L11 | all | Does "disconnect" in the vendor UI call any endpoint on our server? | Disconnect and watch the log |
| L12 | all | How long does the vendor wait on the browser authorize page while a Mac card is pending? | Delay approval by 1, 5 and 15 minutes |
| L13 | all | Do vendors accept an IP-literal URL or a non-443 port? | Only if IP certificates or non-443 R1 come back into scope |
| L14 | Anthropic | Retention of connector tool inputs and outputs | Anthropic privacy documentation or account settings, not read here |
| L15 | prototype | Does the CA's TLS-ALPN-01 validator negotiate TLS 1.3, so a 1.3-only responder passes? | The prototype round trip |

