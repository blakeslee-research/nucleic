"use strict";
var __defProp = Object.defineProperty;
var __getOwnPropDesc = Object.getOwnPropertyDescriptor;
var __getOwnPropNames = Object.getOwnPropertyNames;
var __hasOwnProp = Object.prototype.hasOwnProperty;
var __export = (target, all) => {
  for (var name in all)
    __defProp(target, name, { get: all[name], enumerable: true });
};
var __copyProps = (to, from, except, desc) => {
  if (from && typeof from === "object" || typeof from === "function") {
    for (let key of __getOwnPropNames(from))
      if (!__hasOwnProp.call(to, key) && key !== except)
        __defProp(to, key, { get: () => from[key], enumerable: !(desc = __getOwnPropDesc(from, key)) || desc.enumerable });
  }
  return to;
};
var __toCommonJS = (mod) => __copyProps(__defProp({}, "__esModule", { value: true }), mod);

// src/main.ts
var main_exports = {};
__export(main_exports, {
  default: () => NucleicBridgePlugin
});
module.exports = __toCommonJS(main_exports);
var import_obsidian6 = require("obsidian");

// src/events.ts
var import_node_crypto2 = require("node:crypto");
var import_node_http = require("node:http");
var import_obsidian = require("obsidian");

// src/coalescer.ts
var KeyedCoalescer = class {
  constructor(delayMilliseconds, emit) {
    this.delayMilliseconds = delayMilliseconds;
    this.emit = emit;
  }
  timers = /* @__PURE__ */ new Map();
  schedule(key) {
    const existing = this.timers.get(key);
    if (existing !== void 0) clearTimeout(existing);
    this.timers.set(
      key,
      setTimeout(() => {
        this.timers.delete(key);
        this.emit(key);
      }, this.delayMilliseconds)
    );
  }
  cancel(key) {
    const timer = this.timers.get(key);
    if (timer === void 0) return;
    clearTimeout(timer);
    this.timers.delete(key);
  }
  clear() {
    for (const timer of this.timers.values()) clearTimeout(timer);
    this.timers.clear();
  }
};

// src/etag.ts
var import_node_crypto = require("node:crypto");
function contentEtag(content) {
  return (0, import_node_crypto.createHash)("sha256").update(content, "utf8").digest("hex");
}
function stableId(value) {
  return (0, import_node_crypto.createHash)("sha256").update(value, "utf8").digest("hex").slice(0, 24);
}

// src/ring-buffer.ts
var RingBuffer = class {
  constructor(capacity) {
    this.capacity = capacity;
    if (!Number.isSafeInteger(capacity) || capacity < 1) {
      throw new Error("Ring buffer capacity must be a positive integer");
    }
  }
  values = [];
  push(value) {
    this.values.push(value);
    if (this.values.length > this.capacity) this.values.shift();
  }
  all() {
    return this.values;
  }
  get size() {
    return this.values.length;
  }
};

// src/events.ts
var SECRET_ID = "nucleic-bridge-events-token";
var WEBSOCKET_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
function websocketFrame(payload, opcode = 1) {
  if (payload.length < 126) {
    return Buffer.concat([Buffer.from([128 | opcode, payload.length]), payload]);
  }
  if (payload.length <= 65535) {
    const header2 = Buffer.alloc(4);
    header2[0] = 128 | opcode;
    header2[1] = 126;
    header2.writeUInt16BE(payload.length, 2);
    return Buffer.concat([header2, payload]);
  }
  const header = Buffer.alloc(10);
  header[0] = 128 | opcode;
  header[1] = 127;
  header.writeBigUInt64BE(BigInt(payload.length), 2);
  return Buffer.concat([header, payload]);
}
function rejectUpgrade(socket, status) {
  socket.end(`HTTP/1.1 ${status}\r
Connection: close\r
Content-Length: 0\r
\r
`);
}
function constantTimeTokenMatch(expected, supplied) {
  const expectedBytes = Buffer.from(expected, "utf8");
  const suppliedBytes = Buffer.from(supplied, "utf8");
  const padded = Buffer.alloc(expectedBytes.length);
  suppliedBytes.copy(padded, 0, 0, expectedBytes.length);
  const contentsMatch = (0, import_node_crypto2.timingSafeEqual)(expectedBytes, padded);
  return suppliedBytes.length === expectedBytes.length && contentsMatch;
}
var EventHub = class {
  constructor(plugin, mutations) {
    this.plugin = plugin;
    this.mutations = mutations;
    this.coalescer = new KeyedCoalescer(250, (path2) => {
      void this.emitFile("vault:modify", path2);
    });
  }
  bootId = (0, import_node_crypto2.randomBytes)(16).toString("hex");
  ring = new RingBuffer(1e3);
  clients = /* @__PURE__ */ new Set();
  coalescer;
  server = null;
  token = "";
  sequence = 0;
  _port = 0;
  get port() {
    return this._port;
  }
  get eventToken() {
    return this.token;
  }
  async start() {
    const storedToken = this.plugin.app.secretStorage.getSecret(SECRET_ID);
    this.token = storedToken ?? (0, import_node_crypto2.randomBytes)(32).toString("hex");
    if (storedToken === null) {
      this.plugin.app.secretStorage.setSecret(SECRET_ID, this.token);
    }
    const server = (0, import_node_http.createServer)((_request, response) => {
      response.writeHead(404, { "Content-Type": "text/plain", "Content-Length": "0" });
      response.end();
    });
    this.server = server;
    server.on("upgrade", (request, socket) => this.handleUpgrade(request, socket));
    await new Promise((resolve, reject) => {
      const onError = (error) => reject(error);
      server.once("error", onError);
      server.listen(0, "127.0.0.1", () => {
        server.off("error", onError);
        const address = server.address();
        if (address === null || typeof address === "string") {
          reject(new Error("Could not determine event server port"));
          return;
        }
        this._port = address.port;
        resolve();
      });
    });
  }
  registerObsidianEvents() {
    const register = (event) => this.plugin.registerEvent(event);
    register(
      this.plugin.app.vault.on("create", (file) => {
        void this.emitFile("vault:create", file.path);
      })
    );
    register(
      this.plugin.app.vault.on("modify", (file) => {
        this.coalescer.schedule(file.path);
      })
    );
    register(
      this.plugin.app.vault.on("delete", (file) => {
        this.coalescer.cancel(file.path);
        this.emit("vault:delete", file.path);
      })
    );
    register(
      this.plugin.app.vault.on("rename", (file, oldPath) => {
        this.coalescer.cancel(oldPath);
        void this.emitFile("vault:rename", file.path, oldPath);
      })
    );
    register(
      this.plugin.app.metadataCache.on("changed", (file, data) => {
        this.emit("metadata:changed", file.path, { etag: contentEtag(data) });
      })
    );
    register(
      this.plugin.app.metadataCache.on("resolved", () => {
        this.emit("metadata:resolved", "");
      })
    );
    register(
      this.plugin.app.workspace.on("file-open", (file) => {
        this.emit("workspace:file-open", file?.path ?? "");
      })
    );
    register(
      this.plugin.app.workspace.on("active-leaf-change", () => {
        this.emit("workspace:active-leaf-change", this.plugin.app.workspace.getActiveFile()?.path ?? "");
      })
    );
  }
  info() {
    return { port: this.port, token: this.token, protocol: 1, bootId: this.bootId };
  }
  replay(since, limit) {
    const values = this.ring.all();
    return {
      events: values.filter((event) => event.seq > since).slice(0, limit),
      oldestAvailable: values[0]?.seq ?? this.sequence + 1
    };
  }
  shutdown() {
    this.coalescer.clear();
    for (const client of this.clients) client.destroy();
    this.clients.clear();
    this.server?.close();
    this.server = null;
    this._port = 0;
  }
  async emitFile(type, path2, oldPath) {
    try {
      const file = this.plugin.app.vault.getAbstractFileByPath(path2);
      const etag = file instanceof import_obsidian.TFile ? contentEtag(await this.plugin.app.vault.cachedRead(file)) : void 0;
      this.emit(type, path2, {
        ...oldPath === void 0 ? {} : { oldPath },
        ...etag === void 0 ? {} : { etag }
      });
    } catch {
      this.emit(type, path2, oldPath === void 0 ? {} : { oldPath });
    }
  }
  emit(type, path2, extra = {}) {
    const event = {
      seq: ++this.sequence,
      bootId: this.bootId,
      ts: Date.now(),
      type,
      path: path2,
      ...extra,
      origin: this.mutations.originFor(path2)
    };
    this.ring.push(event);
    const frame = websocketFrame(Buffer.from(JSON.stringify(event), "utf8"));
    for (const client of this.clients) {
      if (!client.destroyed) client.write(frame);
    }
  }
  handleUpgrade(request, socket) {
    if (request.headers.origin !== void 0 || !this.validHost(request.headers.host)) {
      rejectUpgrade(socket, "403 Forbidden");
      return;
    }
    const upgrade = request.headers.upgrade;
    const connection = request.headers.connection;
    const key = request.headers["sec-websocket-key"];
    if (typeof upgrade !== "string" || upgrade.toLowerCase() !== "websocket" || typeof connection !== "string" || !connection.toLowerCase().split(/\s*,\s*/).includes("upgrade") || typeof key !== "string" || request.headers["sec-websocket-version"] !== "13") {
      rejectUpgrade(socket, "400 Bad Request");
      return;
    }
    let suppliedToken = "";
    try {
      suppliedToken = new URL(request.url ?? "/", `http://${request.headers.host ?? "localhost"}`).searchParams.get("token") ?? "";
    } catch {
      rejectUpgrade(socket, "400 Bad Request");
      return;
    }
    if (!constantTimeTokenMatch(this.token, suppliedToken)) {
      rejectUpgrade(socket, "403 Forbidden");
      return;
    }
    const accept = (0, import_node_crypto2.createHash)("sha1").update(`${key}${WEBSOCKET_GUID}`).digest("base64");
    socket.write(
      `HTTP/1.1 101 Switching Protocols\r
Upgrade: websocket\r
Connection: Upgrade\r
Sec-WebSocket-Accept: ${accept}\r
\r
`
    );
    this.clients.add(socket);
    socket.on("close", () => this.clients.delete(socket));
    socket.on("error", () => this.clients.delete(socket));
    this.consumeClientFrames(socket);
  }
  validHost(host) {
    if (host === void 0) return false;
    const match = /^(127\.0\.0\.1|localhost)(?::(\d+))?$/.exec(host.toLowerCase());
    if (match === null) return false;
    const statedPort = match[2];
    return statedPort === void 0 || Number(statedPort) === this.port;
  }
  consumeClientFrames(socket) {
    let buffered = Buffer.alloc(0);
    socket.on("data", (chunk) => {
      buffered = Buffer.concat([buffered, chunk]);
      if (buffered.length > 65536) {
        socket.destroy();
        return;
      }
      while (buffered.length >= 2) {
        const second = buffered[1] ?? 0;
        if ((second & 128) === 0) {
          socket.destroy();
          return;
        }
        let payloadLength = second & 127;
        let offset = 2;
        if (payloadLength === 126) {
          if (buffered.length < 4) return;
          payloadLength = buffered.readUInt16BE(2);
          offset = 4;
        } else if (payloadLength === 127) {
          if (buffered.length < 10) return;
          const longLength = buffered.readBigUInt64BE(2);
          if (longLength > 65536n) {
            socket.destroy();
            return;
          }
          payloadLength = Number(longLength);
          offset = 10;
        }
        if (buffered.length < offset + 4 + payloadLength) return;
        const opcode = (buffered[0] ?? 0) & 15;
        const mask = buffered.subarray(offset, offset + 4);
        const payload = Buffer.from(buffered.subarray(offset + 4, offset + 4 + payloadLength));
        for (let index = 0; index < payload.length; index += 1) {
          payload[index] = (payload[index] ?? 0) ^ (mask[index % 4] ?? 0);
        }
        buffered = buffered.subarray(offset + 4 + payloadLength);
        if (opcode === 8) {
          socket.end(websocketFrame(Buffer.alloc(0), 8));
          return;
        }
        if (opcode === 9) socket.write(websocketFrame(payload, 10));
      }
    });
  }
};

// src/protocol.ts
var BRIDGE_VERSION = "0.1.0";
var API_VERSION = 1;
var BridgeError = class extends Error {
  constructor(code, message, details) {
    super(message);
    this.code = code;
    this.details = details;
    this.name = "BridgeError";
  }
};
function ok(data) {
  return JSON.stringify({ ok: true, data });
}
function failure(error) {
  const bridgeError = error instanceof BridgeError ? error : new BridgeError(
    "INTERNAL",
    error instanceof Error ? error.message : "Unexpected bridge failure"
  );
  return JSON.stringify({
    ok: false,
    error: {
      code: bridgeError.code,
      message: bridgeError.message,
      ...bridgeError.details === void 0 ? {} : { details: bridgeError.details }
    }
  });
}
function stringFlag(data, name, options = {}) {
  const value = data[name];
  if (value === void 0) {
    if (options.required === true) {
      throw new BridgeError("INVALID_ARGS", `Missing required flag: ${name}`);
    }
    return void 0;
  }
  if (value.length === 0 && options.allowEmpty !== true) {
    throw new BridgeError("INVALID_ARGS", `Flag ${name} cannot be empty`);
  }
  return value;
}
function booleanFlag(data, name, defaultValue = false) {
  const value = data[name];
  if (value === void 0) return defaultValue;
  if (value === "true") return true;
  if (value === "false") return false;
  throw new BridgeError("INVALID_ARGS", `Flag ${name} must be true or false`);
}
function integerFlag(data, name, defaultValue, minimum, maximum) {
  const value = stringFlag(data, name);
  if (value === void 0) return defaultValue;
  if (!/^-?\d+$/.test(value)) {
    throw new BridgeError("INVALID_ARGS", `Flag ${name} must be an integer`);
  }
  const parsed = Number(value);
  if (!Number.isSafeInteger(parsed) || parsed < minimum || parsed > maximum) {
    throw new BridgeError(
      "INVALID_ARGS",
      `Flag ${name} must be between ${minimum} and ${maximum}`
    );
  }
  return parsed;
}
function enumFlag(data, name, values, defaultValue) {
  const value = stringFlag(data, name);
  if (value === void 0 && defaultValue !== void 0) return defaultValue;
  if (value !== void 0 && values.includes(value)) return value;
  throw new BridgeError(
    "INVALID_ARGS",
    `Flag ${name} must be one of: ${values.join(", ")}`
  );
}
function parseJson(value, flagName) {
  try {
    return JSON.parse(value);
  } catch {
    throw new BridgeError("INVALID_ARGS", `Flag ${flagName} must contain valid JSON`);
  }
}

// src/internals.ts
function record(value) {
  return typeof value === "object" && value !== null ? value : null;
}
function functionAt(value, key) {
  const candidate = value?.[key];
  return typeof candidate === "function" ? candidate : null;
}
var ObsidianInternals = class {
  constructor(app) {
    this.app = app;
  }
  supportsCommands() {
    const commands = record(this.app["commands"]);
    return functionAt(commands, "listCommands") !== null && functionAt(commands, "executeCommandById") !== null;
  }
  supportsPlugins() {
    const plugins2 = record(this.app["plugins"]);
    return record(plugins2?.["manifests"]) !== null && plugins2?.["enabledPlugins"] instanceof Set;
  }
  listCommands() {
    const commands = record(this.app["commands"]);
    const list = functionAt(commands, "listCommands");
    if (commands === null || list === null) {
      throw new BridgeError("UNSUPPORTED", "Obsidian command internals are unavailable");
    }
    const raw = list.call(commands);
    if (!Array.isArray(raw)) {
      throw new BridgeError("UNSUPPORTED", "Obsidian returned an unsupported command format");
    }
    return raw.flatMap((candidate) => {
      const command2 = record(candidate);
      const id = command2?.["id"];
      const name = command2?.["name"];
      return typeof id === "string" && typeof name === "string" ? [{ id, name }] : [];
    });
  }
  async executeCommand(id) {
    const commands = record(this.app["commands"]);
    const execute = functionAt(commands, "executeCommandById");
    if (commands === null || execute === null) {
      throw new BridgeError("UNSUPPORTED", "Obsidian command internals are unavailable");
    }
    if (!this.listCommands().some((command2) => command2.id === id)) {
      throw new BridgeError("NOT_FOUND", `Command not found: ${id}`);
    }
    const result = await Promise.resolve(execute.call(commands, id));
    if (result === false) throw new BridgeError("NOT_FOUND", `Command not found: ${id}`);
  }
  listPlugins() {
    const plugins2 = record(this.app["plugins"]);
    const manifests = record(plugins2?.["manifests"]);
    const enabledPlugins = plugins2?.["enabledPlugins"];
    if (plugins2 === null || manifests === null || !(enabledPlugins instanceof Set)) {
      throw new BridgeError("UNSUPPORTED", "Obsidian plugin internals are unavailable");
    }
    return Object.entries(manifests).flatMap(([id, value]) => {
      const manifest = record(value);
      const name = manifest?.["name"];
      const version = manifest?.["version"];
      if (typeof name !== "string" || typeof version !== "string") return [];
      return [{ id, name, version, enabled: enabledPlugins.has(id) }];
    }).sort((left, right) => left.id.localeCompare(right.id));
  }
  requirePlugin(id) {
    if (!this.listPlugins().some((plugin) => plugin.id === id)) {
      throw new BridgeError("NOT_FOUND", `Plugin not found: ${id}`);
    }
  }
};

// src/mutation-origin.ts
var MutationOriginTracker = class {
  bridgeMutations = /* @__PURE__ */ new Map();
  mark(path2, now = Date.now()) {
    this.bridgeMutations.set(path2, now + 2e3);
  }
  originFor(path2, now = Date.now()) {
    for (const [candidate, expiresAt] of this.bridgeMutations) {
      if (expiresAt < now) this.bridgeMutations.delete(candidate);
    }
    return (this.bridgeMutations.get(path2) ?? 0) >= now ? "bridge" : "user";
  }
};

// src/verbs/discovery.ts
var import_obsidian4 = require("obsidian");

// src/contract.ts
var path = {
  kind: "string",
  value: "<path>",
  description: "Vault-relative path",
  required: true
};
var ifMatch = {
  kind: "string",
  value: "<etag>",
  description: "Only proceed if the note's current etag matches"
};
var createDirs = {
  kind: "boolean",
  description: "Create missing parent folders"
};
var NOTE_WRITE_MODES = ["create", "overwrite", "append", "prepend"];
var PATCH_OPERATIONS = ["replace", "append", "prepend", "delete"];
var LIST_KINDS = ["notes", "folders", "all", "canvas"];
var SEARCH_MODES = ["text", "tag", "property"];
var GRAPH_KINDS = [
  "graph",
  "backlinks",
  "links",
  "unresolved",
  "orphans",
  "outline",
  "tags"
];
var GRAPH_DIRECTIONS = ["in", "out", "both"];
var PANE_TYPES = ["tab", "split", "window"];
var VERB_CONTRACTS = {
  nucleic: {
    description: "Show Nucleic Bridge version and available command families",
    flags: null
  },
  "nucleic:health": {
    description: "Report bridge, vault, event hub, and capability status",
    flags: null
  },
  "nucleic:note:get": {
    description: "Read a note and its metadata",
    flags: {
      path,
      content: { kind: "boolean", description: "Include note content", default: "true" },
      meta: { kind: "boolean", description: "Include cached metadata", default: "true" }
    }
  },
  "nucleic:note:put": {
    description: "Create or atomically update a note",
    flags: {
      path,
      content: { kind: "string", value: "<text>", description: "New note content", required: true },
      mode: {
        kind: "enum",
        description: "Write mode",
        values: NOTE_WRITE_MODES,
        default: "create"
      },
      ifMatch: { ...ifMatch, description: "Only write if the current etag matches" },
      createDirs
    }
  },
  "nucleic:note:patch": {
    description: "Atomically patch a heading, block, or frontmatter field",
    flags: {
      path,
      op: {
        kind: "enum",
        description: "Patch operation",
        values: PATCH_OPERATIONS,
        required: true
      },
      target: {
        kind: "string",
        value: "<heading:text|block:^id|frontmatter:key>",
        description: "Structured patch target",
        required: true
      },
      content: {
        kind: "string",
        value: "<text>",
        description: "Patch content (not needed for delete)"
      },
      ifMatch: { ...ifMatch, description: "Only patch if the current etag matches" }
    }
  },
  "nucleic:note:frontmatter": {
    description: "Merge and remove frontmatter properties",
    flags: {
      path,
      set: { kind: "string", value: "<json-object>", description: "Properties to merge" },
      unset: {
        kind: "string",
        value: "<key,key>",
        description: "Comma-separated properties to remove"
      }
    }
  },
  "nucleic:note:delete": {
    description: "Trash a note, or permanently delete it when explicitly requested",
    flags: {
      path,
      permanent: {
        kind: "boolean",
        description: "Permanently delete instead of moving to trash"
      },
      ifMatch: { ...ifMatch, description: "Only delete if the current etag matches" }
    }
  },
  "nucleic:note:move": {
    description: "Move or rename a note while updating inbound links",
    flags: {
      path,
      to: { kind: "string", value: "<path>", description: "Destination vault path", required: true },
      createDirs: { ...createDirs, description: "Create missing destination folders" },
      ifMatch: { ...ifMatch, description: "Only move if the source note's current etag matches" }
    }
  },
  "nucleic:list": {
    description: "List vault notes, folders, and canvases",
    flags: {
      path: { kind: "string", value: "<path>", description: "Folder scope (default vault root)" },
      recursive: { kind: "boolean", description: "Include descendants recursively" },
      kind: { kind: "enum", description: "Entry kind", values: LIST_KINDS, default: "all" }
    }
  },
  "nucleic:search": {
    description: "Search note text, tags, or frontmatter properties",
    flags: {
      query: {
        kind: "string",
        value: "<query>",
        description: "Text, tag, or key[=value] query",
        required: true
      },
      mode: { kind: "enum", description: "Search mode", values: SEARCH_MODES, default: "text" },
      path: { kind: "string", value: "<path>", description: "Vault path prefix" },
      limit: { kind: "integer", description: "Maximum results", min: 1, max: 100, default: "20" }
    }
  },
  "nucleic:graph": {
    description: "Read the resolved and unresolved link graph",
    flags: {
      // Optional: `unresolved`, `orphans`, `tags`, and a whole-vault `graph` have no anchor note.
      path: { kind: "string", value: "<path>", description: "Anchor note (default whole vault)" },
      kind: { kind: "enum", description: "Projection", values: GRAPH_KINDS, default: "graph" },
      direction: {
        kind: "enum",
        description: "Traversal direction (kind=graph only)",
        values: GRAPH_DIRECTIONS,
        default: "both"
      },
      depth: {
        kind: "integer",
        description: "Traversal depth (kind=graph only)",
        min: 1,
        max: 2,
        default: "1"
      }
    }
  },
  "nucleic:command": {
    description: "List or execute an Obsidian command",
    flags: {
      id: { kind: "string", value: "<command-id>", description: "Command ID to execute" },
      list: { kind: "boolean", description: "List available commands" }
    },
    exactlyOneOf: ["list", "id"]
  },
  "nucleic:workspace": {
    description: "Open a note or inspect the active workspace",
    flags: {
      open: { kind: "string", value: "<path>", description: "Vault path to open" },
      paneType: { kind: "enum", description: "Pane type", values: PANE_TYPES, default: "tab" },
      reveal: { kind: "boolean", description: "Reveal the newly opened leaf" },
      active: { kind: "boolean", description: "Return active file and a layout summary" }
    }
  },
  "nucleic:plugins": {
    description: "List plugins or read/write a plugin data.json",
    flags: {
      list: { kind: "boolean", description: "List installed plugins" },
      settingsGet: { kind: "string", value: "<plugin-id>", description: "Read plugin data.json" },
      settingsSet: { kind: "string", value: "<plugin-id>", description: "Write plugin data.json" },
      data: {
        kind: "string",
        value: "<json>",
        description: "JSON value for settingsSet",
        requiredWith: "settingsSet"
      }
    },
    exactlyOneOf: ["list", "settingsGet", "settingsSet"]
  },
  "nucleic:events:info": {
    description: "Return loopback WebSocket connection information",
    flags: null
  },
  "nucleic:events:replay": {
    description: "Replay buffered bridge events after a sequence number",
    flags: {
      since: {
        kind: "integer",
        value: "<sequence>",
        description: "Return events newer than this sequence",
        min: 0,
        max: Number.MAX_SAFE_INTEGER,
        default: "0"
      },
      limit: {
        kind: "integer",
        description: "Maximum events",
        min: 1,
        max: 1e3,
        default: "100"
      }
    }
  }
};
function placeholder(flag) {
  if (flag.value !== void 0) return flag.value;
  if (flag.kind === "boolean") return void 0;
  if (flag.values !== void 0) return `<${flag.values.join("|")}>`;
  if (flag.min !== void 0 && flag.max !== void 0) return `<${flag.min}-${flag.max}>`;
  return "<value>";
}
function describe(flag) {
  return flag.default === void 0 ? flag.description : `${flag.description} (default ${flag.default})`;
}
function cliFlags(verb) {
  const contract = VERB_CONTRACTS[verb];
  if (contract.flags === null) return null;
  const result = {};
  for (const [name, flag] of Object.entries(contract.flags)) {
    const value = placeholder(flag);
    const declared = {
      description: describe(flag),
      ...value === void 0 ? {} : { value },
      ...flag.required === true ? { required: true } : {}
    };
    result[name] = declared;
  }
  return result;
}
function verbDescription(verb) {
  return VERB_CONTRACTS[verb].description;
}

// src/path.ts
var import_obsidian2 = require("obsidian");
var PROTECTED_ROOT_SEGMENTS = [".obsidian", ".trash"];
function canonicalSegments(raw) {
  return raw.normalize("NFC").split("/").filter((segment) => segment.length > 0 && segment !== ".");
}
function segmentKey(segment) {
  return segment.replace(/[\u00a0\u202f]/g, " ").normalize("NFKC").trim().toLowerCase();
}
function isProtectedVaultPath(raw) {
  const first = canonicalSegments(raw)[0];
  if (first === void 0) return false;
  return PROTECTED_ROOT_SEGMENTS.includes(segmentKey(first));
}
function bridgePath(raw, options = {}) {
  if (raw.includes("\\") || raw.startsWith("/") || raw.split("/").includes("..")) {
    throw new BridgeError("RESTRICTED", "Path must stay inside the vault");
  }
  const segments = canonicalSegments(raw);
  if (isProtectedVaultPath(raw)) {
    throw new BridgeError("RESTRICTED", `Path is protected: ${segments[0] ?? raw}`);
  }
  const path2 = segments.length === 0 ? "" : (0, import_obsidian2.normalizePath)(segments.join("/"));
  if (path2.length === 0 && options.allowRoot !== true) {
    throw new BridgeError("INVALID_ARGS", "Path cannot be empty");
  }
  if (isProtectedVaultPath(path2)) {
    throw new BridgeError("RESTRICTED", "Path is protected");
  }
  return path2;
}
function sanctionedPluginConfigPath(configDir, pluginId) {
  if (!/^[A-Za-z0-9_-]+$/.test(pluginId)) {
    throw new BridgeError("RESTRICTED", "Plugin ID contains invalid path characters");
  }
  return `${configDir.replace(/\/+$/, "")}/plugins/${pluginId}/data.json`;
}
function requireFile(vault, path2) {
  const item = vault.getAbstractFileByPath(path2);
  if (!(item instanceof import_obsidian2.TFile)) {
    throw new BridgeError("NOT_FOUND", `File not found: ${path2}`);
  }
  return item;
}
async function ensureParentFolders(vault, path2) {
  const segments = path2.split("/").slice(0, -1);
  let current = "";
  for (const segment of segments) {
    current = current.length === 0 ? segment : `${current}/${segment}`;
    const existing = vault.getAbstractFileByPath(current);
    if (existing instanceof import_obsidian2.TFolder) continue;
    if (existing !== null) {
      throw new BridgeError("CONFLICT", `Parent path is not a folder: ${current}`);
    }
    try {
      await vault.createFolder(current);
    } catch (error) {
      if (!(vault.getAbstractFileByPath(current) instanceof import_obsidian2.TFolder)) throw error;
    }
  }
}

// src/verbs/notes.ts
var import_obsidian3 = require("obsidian");

// src/verbs/patch.ts
function linesWithOffsets(content) {
  const lines = [];
  let start = 0;
  for (const match of content.matchAll(/.*(?:\n|$)/g)) {
    const raw = match[0];
    if (raw.length === 0) continue;
    const text = raw.endsWith("\n") ? raw.slice(0, -1) : raw;
    lines.push({ text, start, end: start + raw.length });
    start += raw.length;
  }
  return lines;
}
function combine(original, start, end, replacement) {
  return original.slice(0, start) + replacement + original.slice(end);
}
function patchHeading(original, heading, operation, content) {
  const lines = linesWithOffsets(original);
  const wanted = heading.trim().replace(/^#+\s*/, "");
  const index = lines.findIndex((line) => {
    const match = /^(#{1,6})\s+(.+?)\s*#*\s*$/.exec(line.text);
    return match?.[2]?.trim() === wanted;
  });
  const headingLine = lines[index];
  if (index < 0 || headingLine === void 0) {
    throw new BridgeError("NOT_FOUND", `Heading not found: ${heading}`);
  }
  const level = /^(#{1,6})\s/.exec(headingLine.text)?.[1]?.length ?? 6;
  let sectionEnd = original.length;
  for (let candidateIndex = index + 1; candidateIndex < lines.length; candidateIndex += 1) {
    const candidate = lines[candidateIndex];
    if (candidate === void 0) continue;
    const nextLevel = /^(#{1,6})\s/.exec(candidate.text)?.[1]?.length;
    if (nextLevel !== void 0 && nextLevel <= level) {
      sectionEnd = candidate.start;
      break;
    }
  }
  if (operation === "delete") return combine(original, headingLine.start, sectionEnd, "");
  const bodyStart = headingLine.end;
  const currentBody = original.slice(bodyStart, sectionEnd);
  const normalized = content.length === 0 || content.endsWith("\n") ? content : `${content}
`;
  if (operation === "replace") return combine(original, bodyStart, sectionEnd, normalized);
  if (operation === "prepend") return combine(original, bodyStart, sectionEnd, normalized + currentBody);
  return combine(original, bodyStart, sectionEnd, currentBody + normalized);
}
function patchBlock(original, rawBlockId, operation, content) {
  const id = rawBlockId.replace(/^\^/, "").trim();
  if (!/^[A-Za-z0-9-]+$/.test(id)) {
    throw new BridgeError("INVALID_ARGS", "Invalid block ID");
  }
  const lines = linesWithOffsets(original);
  const idExpression = new RegExp(`(?:^|\\s)\\^${id.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}\\s*$`);
  const idIndex = lines.findIndex((line) => idExpression.test(line.text));
  const idLine = lines[idIndex];
  if (idIndex < 0 || idLine === void 0) {
    throw new BridgeError("NOT_FOUND", `Block not found: ^${id}`);
  }
  let firstIndex = idIndex;
  while (firstIndex > 0) {
    const previous = lines[firstIndex - 1];
    if (previous === void 0 || previous.text.trim() === "" || /^#{1,6}\s/.test(previous.text)) break;
    firstIndex -= 1;
  }
  const firstLine = lines[firstIndex];
  if (firstLine === void 0) throw new BridgeError("INTERNAL", "Could not resolve block range");
  const start = firstLine.start;
  const end = idLine.end;
  if (operation === "delete") return combine(original, start, end, "");
  const current = original.slice(start, end).replace(idExpression, "").trimEnd();
  const updated = operation === "replace" ? content : operation === "prepend" ? `${content}${content.endsWith("\n") ? "" : "\n"}${current}` : `${current}${current.endsWith("\n") ? "" : "\n"}${content}`;
  const replacement = `${updated.trimEnd()} ^${id}
`;
  return combine(original, start, end, replacement);
}

// src/verbs/notes.ts
function markParents(context, path2) {
  const segments = path2.split("/").slice(0, -1);
  for (let index = 1; index <= segments.length; index += 1) {
    context.mutations.mark(segments.slice(0, index).join("/"));
  }
}
function requireExistingParent(context, path2) {
  const parentPath = path2.split("/").slice(0, -1).join("/");
  if (parentPath.length === 0) return;
  if (!(context.app.vault.getAbstractFileByPath(parentPath) instanceof import_obsidian3.TFolder)) {
    throw new BridgeError("NOT_FOUND", `Parent folder not found: ${parentPath}`);
  }
}
function assertEtag(content, expected) {
  if (expected === void 0) return;
  const currentEtag = contentEtag(content);
  if (currentEtag !== expected) {
    throw new BridgeError("CONFLICT", "Note changed since it was read", { currentEtag });
  }
}
function frontmatterFrom(cache) {
  const value = cache?.frontmatter;
  if (value === void 0) return {};
  return Object.fromEntries(Object.entries(value).filter(([key]) => key !== "position"));
}
function makeOutline(headings) {
  const roots = [];
  const stack = [];
  for (const heading of headings) {
    const node = {
      heading: heading.heading,
      level: heading.level,
      line: heading.position.start.line + 1,
      children: []
    };
    while ((stack.at(-1)?.level ?? 0) >= node.level) stack.pop();
    const parent = stack.at(-1);
    if (parent === void 0) roots.push(node);
    else parent.children.push(node);
    stack.push(node);
  }
  return roots;
}
function noteMetadata(context, file, cache) {
  const sourceLinks = context.app.metadataCache.resolvedLinks[file.path] ?? {};
  const unresolved = context.app.metadataCache.unresolvedLinks[file.path] ?? {};
  const backlinks = Object.entries(context.app.metadataCache.resolvedLinks).flatMap(([source, destinations]) => {
    const count = destinations[file.path];
    return count === void 0 ? [] : [{ path: source, count }];
  }).sort((left, right) => left.path.localeCompare(right.path));
  const headings = cache?.headings ?? [];
  return {
    frontmatter: frontmatterFrom(cache),
    tags: cache === null ? [] : (0, import_obsidian3.getAllTags)(cache) ?? [],
    headings: headings.map((heading) => ({
      heading: heading.heading,
      level: heading.level,
      line: heading.position.start.line + 1
    })),
    outline: makeOutline(headings),
    links: Object.entries(sourceLinks).map(([path2, count]) => ({ path: path2, count })),
    backlinks,
    unresolvedLinks: Object.entries(unresolved).map(([path2, count]) => ({ path: path2, count }))
  };
}
async function getNote(context, data) {
  const path2 = bridgePath(stringFlag(data, "path", { required: true }) ?? "");
  const includeContent = booleanFlag(data, "content", true);
  const includeMetadata = booleanFlag(data, "meta", true);
  const file = requireFile(context.app.vault, path2);
  const content = await context.app.vault.cachedRead(file);
  return {
    path: path2,
    ...includeContent ? { content } : {},
    etag: contentEtag(content),
    mtime: file.stat.mtime,
    size: file.stat.size,
    ...includeMetadata ? noteMetadata(context, file, context.app.metadataCache.getFileCache(file)) : {}
  };
}
async function putNote(context, data) {
  const path2 = bridgePath(stringFlag(data, "path", { required: true }) ?? "");
  const content = stringFlag(data, "content", { required: true, allowEmpty: true }) ?? "";
  const mode = enumFlag(data, "mode", NOTE_WRITE_MODES, "create");
  const ifMatch2 = stringFlag(data, "ifMatch");
  const createDirs2 = booleanFlag(data, "createDirs");
  const existing = context.app.vault.getAbstractFileByPath(path2);
  if (mode === "create") {
    if (existing !== null) throw new BridgeError("CONFLICT", `Path already exists: ${path2}`);
    if (ifMatch2 !== void 0) {
      throw new BridgeError("CONFLICT", "Cannot match an etag for a note that does not exist", {
        currentEtag: null
      });
    }
    if (createDirs2) {
      markParents(context, path2);
      await ensureParentFolders(context.app.vault, path2);
    } else requireExistingParent(context, path2);
    context.mutations.mark(path2);
    const file = await context.app.vault.create(path2, content);
    return { path: file.path, etag: contentEtag(content) };
  }
  if (!(existing instanceof import_obsidian3.TFile)) throw new BridgeError("NOT_FOUND", `File not found: ${path2}`);
  context.mutations.mark(path2);
  const updated = await context.app.vault.process(existing, (current) => {
    assertEtag(current, ifMatch2);
    if (mode === "overwrite") return content;
    if (mode === "append") return current + content;
    return content + current;
  });
  return { path: path2, etag: contentEtag(updated) };
}
function validFrontmatterKey(key) {
  const trimmed = key.trim();
  if (trimmed.length === 0) throw new BridgeError("INVALID_ARGS", "Frontmatter key cannot be empty");
  if (["__proto__", "constructor", "prototype"].includes(trimmed)) {
    throw new BridgeError("RESTRICTED", `Frontmatter key is restricted: ${trimmed}`);
  }
  return trimmed;
}
async function patchFrontmatterTarget(context, file, key, operation, content, ifMatch2) {
  assertEtag(await context.app.vault.cachedRead(file), ifMatch2);
  context.mutations.mark(file.path);
  await context.app.fileManager.processFrontMatter(file, (frontmatter) => {
    if (operation === "delete") {
      delete frontmatter[key];
      return;
    }
    const oldValue = frontmatter[key];
    const oldText = oldValue === void 0 ? "" : String(oldValue);
    frontmatter[key] = operation === "replace" ? content : operation === "append" ? oldText + content : content + oldText;
  });
  return context.app.vault.cachedRead(file);
}
async function patchNote(context, data) {
  const path2 = bridgePath(stringFlag(data, "path", { required: true }) ?? "");
  const operation = enumFlag(data, "op", PATCH_OPERATIONS);
  const target = stringFlag(data, "target", { required: true }) ?? "";
  const content = stringFlag(data, "content", {
    required: operation !== "delete",
    allowEmpty: true
  }) ?? "";
  const ifMatch2 = stringFlag(data, "ifMatch");
  const file = requireFile(context.app.vault, path2);
  let updated;
  if (target.startsWith("frontmatter:")) {
    const key = validFrontmatterKey(target.slice("frontmatter:".length));
    updated = await patchFrontmatterTarget(context, file, key, operation, content, ifMatch2);
  } else {
    context.mutations.mark(path2);
    updated = await context.app.vault.process(file, (current) => {
      assertEtag(current, ifMatch2);
      if (target.startsWith("heading:")) {
        return patchHeading(current, target.slice("heading:".length), operation, content);
      }
      if (target.startsWith("block:")) {
        return patchBlock(current, target.slice("block:".length), operation, content);
      }
      throw new BridgeError(
        "INVALID_ARGS",
        "Target must start with heading:, block:, or frontmatter:"
      );
    });
  }
  return { path: path2, etag: contentEtag(updated) };
}
async function updateFrontmatter(context, data) {
  const path2 = bridgePath(stringFlag(data, "path", { required: true }) ?? "");
  const setValue = stringFlag(data, "set", { allowEmpty: false });
  const unsetValue = stringFlag(data, "unset", { allowEmpty: false });
  if (setValue === void 0 && unsetValue === void 0) {
    throw new BridgeError("INVALID_ARGS", "Provide set, unset, or both");
  }
  const set = setValue === void 0 ? {} : parseJson(setValue, "set");
  if (typeof set !== "object" || set === null || Array.isArray(set)) {
    throw new BridgeError("INVALID_ARGS", "Flag set must contain a JSON object");
  }
  const entries = Object.entries(set).map(([key, value]) => [
    validFrontmatterKey(key),
    value
  ]);
  const unset = (unsetValue ?? "").split(",").map((key) => key.trim()).filter((key) => key.length > 0).map(validFrontmatterKey);
  const file = requireFile(context.app.vault, path2);
  let merged = {};
  context.mutations.mark(path2);
  await context.app.fileManager.processFrontMatter(file, (frontmatter) => {
    for (const [key, value] of entries) frontmatter[key] = value;
    for (const key of unset) delete frontmatter[key];
    merged = Object.fromEntries(Object.entries(frontmatter).filter(([key]) => key !== "position"));
  });
  return merged;
}
async function deleteNote(context, data) {
  const path2 = bridgePath(stringFlag(data, "path", { required: true }) ?? "");
  const permanent = booleanFlag(data, "permanent");
  const ifMatch2 = stringFlag(data, "ifMatch");
  const file = requireFile(context.app.vault, path2);
  if (ifMatch2 !== void 0) assertEtag(await context.app.vault.read(file), ifMatch2);
  context.mutations.mark(path2);
  if (permanent) await context.app.vault.delete(file);
  else await context.app.fileManager.trashFile(file);
  return {};
}
async function moveNote(context, data) {
  const path2 = bridgePath(stringFlag(data, "path", { required: true }) ?? "");
  const destination = bridgePath(stringFlag(data, "to", { required: true }) ?? "");
  const createDirs2 = booleanFlag(data, "createDirs");
  const ifMatch2 = stringFlag(data, "ifMatch");
  const file = requireFile(context.app.vault, path2);
  if (ifMatch2 !== void 0) assertEtag(await context.app.vault.read(file), ifMatch2);
  if (context.app.vault.getAbstractFileByPath(destination) !== null) {
    throw new BridgeError("CONFLICT", `Destination already exists: ${destination}`);
  }
  if (createDirs2) {
    markParents(context, destination);
    await ensureParentFolders(context.app.vault, destination);
  } else requireExistingParent(context, destination);
  context.mutations.mark(path2);
  context.mutations.mark(destination);
  await context.app.fileManager.renameFile(file, destination);
  return {};
}
function contractVerb(command2, handler) {
  return { command: command2, description: verbDescription(command2), flags: cliFlags(command2), handler };
}
function noteVerbs(context) {
  return [
    contractVerb("nucleic:note:get", (data) => getNote(context, data)),
    contractVerb("nucleic:note:put", (data) => putNote(context, data)),
    contractVerb("nucleic:note:patch", (data) => patchNote(context, data)),
    contractVerb("nucleic:note:frontmatter", (data) => updateFrontmatter(context, data)),
    contractVerb("nucleic:note:delete", (data) => deleteNote(context, data)),
    contractVerb("nucleic:note:move", (data) => moveNote(context, data))
  ];
}

// src/verbs/discovery.ts
function inScope(path2, scope, recursive) {
  if (scope.length === 0) return recursive || !path2.includes("/");
  if (!path2.startsWith(`${scope}/`)) return false;
  return recursive || !path2.slice(scope.length + 1).includes("/");
}
async function listVault(context, data) {
  const rawPath = stringFlag(data, "path", { allowEmpty: true }) ?? "";
  const scope = bridgePath(rawPath, { allowRoot: true });
  const recursive = booleanFlag(data, "recursive");
  const kind = enumFlag(data, "kind", LIST_KINDS, "all");
  if (scope.length > 0 && !(context.app.vault.getAbstractFileByPath(scope) instanceof import_obsidian4.TFolder)) {
    throw new BridgeError("NOT_FOUND", `Folder not found: ${scope}`);
  }
  const entries = context.app.vault.getAllLoadedFiles().filter((item) => item.path.length > 0 && inScope(item.path, scope, recursive)).flatMap((item) => {
    if (item instanceof import_obsidian4.TFolder) {
      return kind === "folders" || kind === "all" ? [{ path: item.path, type: "folder", mtime: 0, size: 0 }] : [];
    }
    if (!(item instanceof import_obsidian4.TFile)) return [];
    const type = item.extension === "md" ? "note" : item.extension === "canvas" ? "canvas" : "file";
    const included = kind === "all" || kind === "notes" && type === "note" || kind === "canvas" && type === "canvas";
    return included ? [{ path: item.path, type, mtime: item.stat.mtime, size: item.stat.size }] : [];
  }).sort((left, right) => left.path.localeCompare(right.path));
  return { entries };
}
function offsetMatch(content, start) {
  const lineStart = content.lastIndexOf("\n", Math.max(0, start - 1)) + 1;
  const lineEndCandidate = content.indexOf("\n", start);
  const lineEnd = lineEndCandidate === -1 ? content.length : lineEndCandidate;
  const line = content.slice(0, lineStart).split("\n").length;
  const full = content.slice(lineStart, lineEnd).trim();
  const snippet = full.length <= 240 ? full : `${full.slice(0, 237)}...`;
  return { line, snippet };
}
function scopeMarkdownFiles(context, path2) {
  return context.app.vault.getMarkdownFiles().filter((file) => path2.length === 0 || file.path === path2 || file.path.startsWith(`${path2}/`));
}
async function textSearch(context, files, query) {
  const search = (0, import_obsidian4.prepareSimpleSearch)(query);
  const results = [];
  for (const file of files) {
    const content = await context.app.vault.cachedRead(file);
    const result = search(content);
    if (result === null) continue;
    results.push({
      path: file.path,
      score: result.score,
      matches: result.matches.slice(0, 8).map(([start]) => offsetMatch(content, start))
    });
  }
  return results;
}
async function tagSearch(context, files, query) {
  const wanted = query.startsWith("#") ? query.toLowerCase() : `#${query.toLowerCase()}`;
  const results = [];
  for (const file of files) {
    const cache = context.app.metadataCache.getFileCache(file);
    const tags = cache === null ? [] : (0, import_obsidian4.getAllTags)(cache) ?? [];
    const matching = tags.filter((tag) => tag.toLowerCase().includes(wanted));
    if (matching.length === 0) continue;
    const content = await context.app.vault.cachedRead(file);
    const positioned = (cache?.tags ?? []).filter((tag) => tag.tag.toLowerCase().includes(wanted)).slice(0, 8).map((tag) => offsetMatch(content, tag.position.start.offset));
    results.push({
      path: file.path,
      score: matching.reduce(
        (best, tag) => Math.max(
          best,
          tag.toLowerCase() === wanted ? 100 : tag.toLowerCase().startsWith(wanted) ? 75 : 50
        ),
        0
      ),
      matches: positioned.length > 0 ? positioned : [{ line: 1, snippet: matching.join(", ") }]
    });
  }
  return results;
}
function stringifyProperty(value) {
  if (typeof value === "string") return value;
  try {
    return JSON.stringify(value) ?? String(value);
  } catch {
    return String(value);
  }
}
function propertySearch(context, files, query) {
  const separator = query.indexOf("=");
  const wantedKey = (separator === -1 ? query : query.slice(0, separator)).trim().toLowerCase();
  const wantedValue = separator === -1 ? null : query.slice(separator + 1).trim();
  if (wantedKey.length === 0) {
    throw new BridgeError("INVALID_ARGS", "Property query must be key or key=value");
  }
  const searchValue = wantedValue === null ? null : (0, import_obsidian4.prepareSimpleSearch)(wantedValue);
  const results = [];
  for (const file of files) {
    const frontmatter = context.app.metadataCache.getFileCache(file)?.frontmatter;
    if (frontmatter === void 0) continue;
    const found = Object.entries(frontmatter).find(
      ([key]) => key !== "position" && key.toLowerCase() === wantedKey
    );
    if (found === void 0) continue;
    const rendered = stringifyProperty(found[1]);
    const match = searchValue?.(rendered) ?? null;
    if (searchValue !== null && match === null) continue;
    results.push({
      path: file.path,
      score: match?.score ?? 100,
      matches: [{ line: 1, snippet: `${found[0]}: ${rendered}` }]
    });
  }
  return results;
}
async function searchVault(context, data) {
  const query = stringFlag(data, "query", { required: true }) ?? "";
  const mode = enumFlag(data, "mode", SEARCH_MODES, "text");
  const rawPath = stringFlag(data, "path", { allowEmpty: true }) ?? "";
  const scope = bridgePath(rawPath, { allowRoot: true });
  const limit = integerFlag(data, "limit", 20, 1, 100);
  const files = scopeMarkdownFiles(context, scope);
  const results = mode === "text" ? await textSearch(context, files, query) : mode === "tag" ? await tagSearch(context, files, query) : propertySearch(context, files, query);
  results.sort((left, right) => right.score - left.score || left.path.localeCompare(right.path));
  return results.slice(0, limit);
}
function sortEdges(edges) {
  return [...edges].sort(
    (left, right) => left.source.localeCompare(right.source) || left.target.localeCompare(right.target)
  );
}
function sortRefs(refs) {
  return [...refs].sort((left, right) => left.path.localeCompare(right.path));
}
function inGraphScope(path2, scope) {
  return scope.length === 0 || path2 === scope || path2.startsWith(`${scope}/`);
}
function toRefs(destinations) {
  return sortRefs(Object.entries(destinations ?? {}).map(([path2, count]) => ({ path: path2, count })));
}
function flattenLinkMap(links, scope) {
  const edges = [];
  for (const [source, destinations] of Object.entries(links)) {
    if (!inGraphScope(source, scope)) continue;
    for (const [target, count] of Object.entries(destinations)) {
      edges.push({ source, target, count });
    }
  }
  return sortEdges(edges);
}
function neighbourhood(context, path2, direction, depth) {
  const resolved = context.app.metadataCache.resolvedLinks;
  const unresolvedLinks = context.app.metadataCache.unresolvedLinks;
  const nodes = /* @__PURE__ */ new Set([path2]);
  const edges = /* @__PURE__ */ new Map();
  const unresolved = /* @__PURE__ */ new Map();
  let frontier = [path2];
  for (let level = 0; level < depth; level += 1) {
    const next = /* @__PURE__ */ new Set();
    for (const node of frontier) {
      if (direction === "out" || direction === "both") {
        for (const [target, count] of Object.entries(resolved[node] ?? {})) {
          edges.set(`${node}\0${target}`, { source: node, target, count });
          if (!nodes.has(target)) next.add(target);
          nodes.add(target);
        }
        for (const [target, count] of Object.entries(unresolvedLinks[node] ?? {})) {
          unresolved.set(`${node}\0${target}`, { source: node, target, count });
        }
      }
      if (direction === "in" || direction === "both") {
        for (const [source, destinations] of Object.entries(resolved)) {
          const count = destinations[node];
          if (count === void 0) continue;
          edges.set(`${source}\0${node}`, { source, target: node, count });
          if (!nodes.has(source)) next.add(source);
          nodes.add(source);
        }
      }
    }
    frontier = [...next];
  }
  return {
    nodes: [...nodes].sort().map((nodePath) => ({ path: nodePath })),
    edges: sortEdges([...edges.values()]),
    unresolved: sortEdges([...unresolved.values()])
  };
}
function wholeGraph(context) {
  const resolved = context.app.metadataCache.resolvedLinks;
  const nodes = new Set(context.app.vault.getMarkdownFiles().map((file) => file.path));
  const edges = [];
  for (const [source, destinations] of Object.entries(resolved)) {
    nodes.add(source);
    for (const [target, count] of Object.entries(destinations)) {
      nodes.add(target);
      edges.push({ source, target, count });
    }
  }
  return {
    nodes: [...nodes].sort().map((nodePath) => ({ path: nodePath })),
    edges: sortEdges(edges),
    unresolved: flattenLinkMap(context.app.metadataCache.unresolvedLinks, "")
  };
}
async function graph(context, data) {
  const kind = enumFlag(data, "kind", GRAPH_KINDS, "graph");
  const direction = enumFlag(data, "direction", GRAPH_DIRECTIONS, "both");
  const depth = integerFlag(data, "depth", 1, 1, 2);
  const scope = bridgePath(stringFlag(data, "path", { allowEmpty: true }) ?? "", {
    allowRoot: true
  });
  const anchor = () => {
    if (scope.length === 0) {
      throw new BridgeError("INVALID_ARGS", `Flag path is required when kind is ${kind}`);
    }
    return requireFile(context.app.vault, scope);
  };
  const scopeValue = scope.length === 0 ? null : scope;
  const resolved = context.app.metadataCache.resolvedLinks;
  switch (kind) {
    case "backlinks": {
      const file = anchor();
      const backlinks = sortRefs(
        Object.entries(resolved).flatMap(([source, destinations]) => {
          const count = destinations[file.path];
          return count === void 0 ? [] : [{ path: source, count }];
        })
      );
      return { kind, path: file.path, backlinks };
    }
    case "links": {
      const file = anchor();
      return {
        kind,
        path: file.path,
        links: toRefs(resolved[file.path]),
        unresolved: toRefs(context.app.metadataCache.unresolvedLinks[file.path])
      };
    }
    case "outline": {
      const file = anchor();
      const cache = context.app.metadataCache.getFileCache(file);
      return { kind, path: file.path, outline: makeOutline(cache?.headings ?? []) };
    }
    case "unresolved": {
      return {
        kind,
        path: scopeValue,
        unresolved: flattenLinkMap(context.app.metadataCache.unresolvedLinks, scope)
      };
    }
    case "orphans": {
      const linked = /* @__PURE__ */ new Set();
      for (const destinations of Object.values(resolved)) {
        for (const target of Object.keys(destinations)) linked.add(target);
      }
      const orphans = context.app.vault.getMarkdownFiles().filter((file) => inGraphScope(file.path, scope) && !linked.has(file.path)).map((file) => file.path).sort();
      return { kind, path: scopeValue, orphans };
    }
    case "tags": {
      const counts = /* @__PURE__ */ new Map();
      for (const file of context.app.vault.getMarkdownFiles()) {
        if (!inGraphScope(file.path, scope)) continue;
        const cache = context.app.metadataCache.getFileCache(file);
        const tags2 = cache === null ? [] : (0, import_obsidian4.getAllTags)(cache) ?? [];
        for (const tag of new Set(tags2)) {
          const paths = counts.get(tag) ?? [];
          paths.push(file.path);
          counts.set(tag, paths);
        }
      }
      const tags = [...counts.entries()].map(([tag, paths]) => ({ tag, count: paths.length, paths: paths.sort() })).sort((left, right) => right.count - left.count || left.tag.localeCompare(right.tag));
      return { kind, path: scopeValue, tags };
    }
    default: {
      const projection = scope.length === 0 ? wholeGraph(context) : neighbourhood(context, anchor().path, direction, depth);
      return { kind, path: scopeValue, ...projection };
    }
  }
}
function discoveryVerbs(context) {
  return [
    contractVerb("nucleic:list", (data) => listVault(context, data)),
    contractVerb("nucleic:search", (data) => searchVault(context, data)),
    contractVerb("nucleic:graph", (data) => graph(context, data))
  ];
}

// src/verbs/runtime.ts
var import_obsidian5 = require("obsidian");
function health(context) {
  const vaultName = context.app.vault.getName();
  const vaultPath = context.app.vault.adapter instanceof import_obsidian5.FileSystemAdapter ? context.app.vault.adapter.getBasePath() : vaultName;
  const capabilities = ["notes", "list", "search", "graph", "workspace", "events"];
  if (context.internals.supportsCommands()) capabilities.push("commands");
  if (context.internals.supportsPlugins()) capabilities.push("plugins", "plugin-settings");
  return {
    bridgeVersion: BRIDGE_VERSION,
    apiVersion: API_VERSION,
    obsidianVersion: import_obsidian5.apiVersion,
    vaultId: stableId(vaultPath),
    vaultName,
    vaultPath,
    eventPort: context.events.port,
    capabilities
  };
}
async function command(context, data) {
  const list = booleanFlag(data, "list");
  const id = stringFlag(data, "id");
  if (list === (id !== void 0)) {
    throw new BridgeError("INVALID_ARGS", "Provide exactly one of list or id");
  }
  if (list) return context.internals.listCommands();
  await context.internals.executeCommand(id ?? "");
  return { executed: true };
}
function layoutSummary(context) {
  const viewTypes = {};
  let leafCount = 0;
  context.app.workspace.iterateAllLeaves((leaf) => {
    leafCount += 1;
    const type = leaf.view.getViewType();
    viewTypes[type] = (viewTypes[type] ?? 0) + 1;
  });
  return {
    leafCount,
    viewTypes,
    activeViewType: context.app.workspace.activeLeaf?.view.getViewType() ?? null
  };
}
async function workspace(context, data) {
  const open = stringFlag(data, "open");
  const paneType = enumFlag(data, "paneType", PANE_TYPES, "tab");
  const reveal = booleanFlag(data, "reveal");
  const includeActive = booleanFlag(data, "active");
  if (open === void 0 && !includeActive) {
    throw new BridgeError("INVALID_ARGS", "Provide open or active");
  }
  const result = {};
  if (open !== void 0) {
    const path2 = bridgePath(open);
    requireFile(context.app.vault, path2);
    await context.app.workspace.openLinkText(path2, "", paneType, { active: true });
    if (reveal && context.app.workspace.activeLeaf !== null) {
      await context.app.workspace.revealLeaf(context.app.workspace.activeLeaf);
    }
    result["opened"] = path2;
  }
  if (includeActive) {
    result["activeFile"] = context.app.workspace.getActiveFile()?.path ?? null;
    result["layoutSummary"] = layoutSummary(context);
  }
  return result;
}
async function plugins(context, data) {
  const list = booleanFlag(data, "list");
  const settingsGetRaw = stringFlag(data, "settingsGet");
  const settingsSetRaw = stringFlag(data, "settingsSet");
  const selected = Number(list) + Number(settingsGetRaw !== void 0) + Number(settingsSetRaw !== void 0);
  if (selected !== 1) {
    throw new BridgeError("INVALID_ARGS", "Provide exactly one of list, settingsGet, or settingsSet");
  }
  if (list) return context.internals.listPlugins();
  const id = settingsGetRaw ?? settingsSetRaw ?? "";
  const path2 = sanctionedPluginConfigPath(context.app.vault.configDir, id);
  context.internals.requirePlugin(id);
  if (settingsGetRaw !== void 0) {
    if (!await context.app.vault.adapter.exists(path2)) return {};
    const raw = await context.app.vault.adapter.read(path2);
    try {
      return JSON.parse(raw);
    } catch {
      throw new BridgeError("INTERNAL", `Plugin settings are not valid JSON: ${id}`);
    }
  }
  const rawData = stringFlag(data, "data", { required: true, allowEmpty: false }) ?? "";
  const parsed = parseJson(rawData, "data");
  await context.app.vault.adapter.write(path2, `${JSON.stringify(parsed, null, 2)}
`);
  return parsed;
}
function replay(context, data) {
  const since = integerFlag(data, "since", 0, 0, Number.MAX_SAFE_INTEGER);
  const limit = integerFlag(data, "limit", 100, 1, 1e3);
  return context.events.replay(since, limit);
}
function runtimeVerbs(context) {
  return [
    contractVerb("nucleic", async () => ({
      bridgeVersion: BRIDGE_VERSION,
      apiVersion: API_VERSION,
      commands: ["health", "note", "list", "search", "graph", "command", "workspace", "plugins", "events"]
    })),
    contractVerb("nucleic:health", async () => health(context)),
    contractVerb("nucleic:command", (data) => command(context, data)),
    contractVerb("nucleic:workspace", (data) => workspace(context, data)),
    contractVerb("nucleic:plugins", (data) => plugins(context, data)),
    contractVerb("nucleic:events:info", async () => context.events.info()),
    contractVerb("nucleic:events:replay", async (data) => replay(context, data))
  ];
}

// src/main.ts
var NucleicBridgePlugin = class extends import_obsidian6.Plugin {
  eventHub = null;
  unloading = false;
  async onload() {
    const mutations = new MutationOriginTracker();
    const events = new EventHub(this, mutations);
    this.eventHub = events;
    await events.start();
    const context = {
      app: this.app,
      events,
      internals: new ObsidianInternals(this.app),
      mutations
    };
    const verbs = [
      ...runtimeVerbs(context),
      ...noteVerbs(context),
      ...discoveryVerbs(context)
    ];
    for (const verb of verbs) {
      this.registerCliHandler(
        verb.command,
        verb.description,
        verb.flags,
        (data) => Promise.resolve(verb.handler(data)).then(ok).catch(failure)
      );
    }
    this.app.workspace.onLayoutReady(() => {
      if (!this.unloading) events.registerObsidianEvents();
    });
  }
  onunload() {
    this.unloading = true;
    this.eventHub?.shutdown();
    this.eventHub = null;
  }
};
