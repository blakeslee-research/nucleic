# Nucleic Bridge for Obsidian

Nucleic Bridge is Nucleic's first-party desktop-only Obsidian plugin. It exposes structured request/response operations through Obsidian 1.12's local CLI and a loopback WebSocket stream for change notifications. Every CLI response is JSON:

```json
{"ok":true,"data":{}}
{"ok":false,"error":{"code":"NOT_FOUND","message":"...","details":{}}}
```

Stable error codes are `NOT_FOUND`, `CONFLICT`, `RESTRICTED`, `UNSUPPORTED`, `INVALID_ARGS`, and `INTERNAL`. The bridge API version starts at `1` and changes only for breaking wire changes. Note etags are bare lowercase SHA-256 hex (no algorithm prefix), computed over the exact UTF-8 note content.

## CLI verbs

| Verb | Purpose and flags |
| --- | --- |
| `nucleic` | Short bridge version/help response. |
| `nucleic:health` | Bridge/API/Obsidian versions, vault identity/path, event port, and feature-detected capabilities. |
| `nucleic:note:get` | Read a note: `path=`, optional `content?`, `meta?`. |
| `nucleic:note:put` | Create or atomically update: `path=`, `content=`, `mode=create\|overwrite\|append\|prepend`, `ifMatch=`, `createDirs?`. |
| `nucleic:note:patch` | Patch `heading:<text>`, `block:<^id>`, or `frontmatter:<key>` with `op=replace\|append\|prepend\|delete`, `content=`, `ifMatch=`. |
| `nucleic:note:frontmatter` | Merge `set=<json-object>` and remove `unset=<comma-keys>` through Obsidian's frontmatter API. |
| `nucleic:note:delete` | Trash `path=` by default; `permanent?` opts into permanent deletion; optional `ifMatch=` guards against changes. |
| `nucleic:note:move` | Move `path=` to `to=` through Obsidian's link-aware file manager; optional `createDirs?` and `ifMatch=` (source etag guard). |
| `nucleic:list` | List `path=` with `recursive?` and `kind=notes\|folders\|all\|canvas`. |
| `nucleic:search` | Search `query=` in `mode=text\|tag\|property`, optionally scoped by `path=` and capped by `limit=` (20 default, 100 maximum). Property queries are `key` or `key=value`. |
| `nucleic:graph` | Query `kind=graph\|backlinks\|links\|unresolved\|orphans\|outline\|tags` (default `graph`) with optional `path=` (required for note-anchored projections); `direction=in\|out\|both` (default `both`) and `depth=1\|2` (default `1`) apply to `kind=graph`. |
| `nucleic:command` | `list?` commands or execute `id=`. Undocumented Obsidian access is feature-detected and isolated in `src/internals.ts`. |
| `nucleic:workspace` | `open=<path>` into `paneType=tab\|split\|window`, optionally `reveal?`; `active?` returns the active file and layout summary. |
| `nucleic:plugins` | `list?`, `settingsGet=<id>`, or `settingsSet=<id>` with `data=<json>`. Settings use the vault adapter's plugin `data.json`; enable/disable/install remain Obsidian CLI responsibilities. |
| `nucleic:events:info` | Loopback port, bearer token, protocol version, and per-load `bootId`. |
| `nucleic:events:replay` | Buffered events newer than `since=<seq>`, optionally capped by `limit=` (100 default, 1000 maximum). |

Run `obsidian help nucleic:<verb>` for the registered flag descriptions.

## Event stream and security

The event server listens on an ephemeral port bound explicitly to `127.0.0.1`. Connect to:

```text
ws://127.0.0.1:<port>/?token=<token-from-nucleic:events:info>
```

The server rejects every request with an `Origin` header, rejects non-loopback `Host` values (and mismatched stated ports), and compares the 256-bit token in constant time. The token is generated with Node's CSPRNG and stored in Obsidian `secretStorage`; it is disclosed only through the local, OS-owner-authenticated Obsidian CLI. No TCP listener accepts non-loopback traffic, and the plugin exposes no eval, devtools, or CDP surface.

Every envelope contains `seq`, `bootId`, `ts`, `type`, `path`, optional `oldPath`/`etag`, and `origin` (`user` or `bridge`). Sequence numbers increase for one plugin load. Clients compare `bootId` to detect reloads and perform a full resync. A 1000-event ring supports replay. Vault modifies are coalesced per path for 250 ms, and mutation verbs mark their resulting events as bridge-originated for roughly two seconds. Unload destroys every client socket and closes the server.

The WebSocket implementation is intentionally hand-rolled over Node `http`/`net`: the bridge only sends small JSON text frames and handles client close/ping frames, so this keeps the deployed artifact dependency-free and makes the loopback/authentication boundary easy to audit. Obsidian, Electron, and Node built-ins remain external in the esbuild bundle.

## Build and test

From `obsidian-bridge/`:

```sh
npm install
npm test
npm run build
```

`npm run build` first runs strict `tsc --noEmit`, then bundles CommonJS for Obsidian and stages `manifest.json`, `main.js`, and `styles.css` into `Sources/NucleicApp/Resources/ObsidianBridge/`.
