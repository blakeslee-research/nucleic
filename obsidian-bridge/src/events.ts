import { createHash, randomBytes, timingSafeEqual } from "node:crypto";
import { createServer, type IncomingMessage, type Server } from "node:http";
import type { Duplex } from "node:stream";
import { TFile, type EventRef, type Plugin } from "obsidian";
import { KeyedCoalescer } from "./coalescer";
import { contentEtag } from "./etag";
import { MutationOriginTracker, type EventOrigin } from "./mutation-origin";
import { BridgeError } from "./protocol";
import { RingBuffer } from "./ring-buffer";

const SECRET_ID = "nucleic-bridge-events-token";
const WEBSOCKET_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

export type BridgeEventType =
  | "vault:create"
  | "vault:modify"
  | "vault:delete"
  | "vault:rename"
  | "metadata:changed"
  | "metadata:resolved"
  | "workspace:file-open"
  | "workspace:active-leaf-change";

export interface BridgeEvent {
  seq: number;
  bootId: string;
  ts: number;
  type: BridgeEventType;
  path: string;
  oldPath?: string;
  etag?: string;
  origin: EventOrigin;
}

/**
 * RFC 6455 server frame: FIN + opcode, then the payload length as 7 bits, 7+16, or 7+64. The
 * extended length starts at byte 2 — writing it at byte 1 overwrites the 126/127 marker it is
 * introducing, which silently corrupts every frame of 126 bytes or more.
 */
export function websocketFrame(payload: Buffer, opcode = 0x1): Buffer {
  if (payload.length < 126) {
    return Buffer.concat([Buffer.from([0x80 | opcode, payload.length]), payload]);
  }
  if (payload.length <= 0xffff) {
    const header = Buffer.alloc(4);
    header[0] = 0x80 | opcode;
    header[1] = 126;
    header.writeUInt16BE(payload.length, 2);
    return Buffer.concat([header, payload]);
  }
  const header = Buffer.alloc(10);
  header[0] = 0x80 | opcode;
  header[1] = 127;
  header.writeBigUInt64BE(BigInt(payload.length), 2);
  return Buffer.concat([header, payload]);
}

function rejectUpgrade(socket: Duplex, status: "400 Bad Request" | "403 Forbidden"): void {
  socket.end(`HTTP/1.1 ${status}\r\nConnection: close\r\nContent-Length: 0\r\n\r\n`);
}

export function constantTimeTokenMatch(expected: string, supplied: string): boolean {
  const expectedBytes = Buffer.from(expected, "utf8");
  const suppliedBytes = Buffer.from(supplied, "utf8");
  const padded = Buffer.alloc(expectedBytes.length);
  suppliedBytes.copy(padded, 0, 0, expectedBytes.length);
  const contentsMatch = timingSafeEqual(expectedBytes, padded);
  return suppliedBytes.length === expectedBytes.length && contentsMatch;
}

export class EventHub {
  readonly bootId = randomBytes(16).toString("hex");
  private readonly ring = new RingBuffer<BridgeEvent>(1_000);
  private readonly clients = new Set<Duplex>();
  private readonly coalescer: KeyedCoalescer;
  private server: Server | null = null;
  private token = "";
  private sequence = 0;
  private _port = 0;

  constructor(
    private readonly plugin: Plugin,
    private readonly mutations: MutationOriginTracker,
  ) {
    this.coalescer = new KeyedCoalescer(250, (path) => {
      void this.emitFile("vault:modify", path);
    });
  }

  get port(): number {
    return this._port;
  }

  get eventToken(): string {
    return this.token;
  }

  async start(): Promise<void> {
    const storedToken = this.plugin.app.secretStorage.getSecret(SECRET_ID);
    this.token = storedToken ?? randomBytes(32).toString("hex");
    if (storedToken === null) {
      this.plugin.app.secretStorage.setSecret(SECRET_ID, this.token);
    }

    const server = createServer((_request, response) => {
      response.writeHead(404, { "Content-Type": "text/plain", "Content-Length": "0" });
      response.end();
    });
    this.server = server;
    server.on("upgrade", (request, socket) => this.handleUpgrade(request, socket));
    await new Promise<void>((resolve, reject) => {
      const onError = (error: Error): void => reject(error);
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

  registerObsidianEvents(): void {
    const register = (event: EventRef): void => this.plugin.registerEvent(event);
    register(
      this.plugin.app.vault.on("create", (file) => {
        void this.emitFile("vault:create", file.path);
      }),
    );
    register(
      this.plugin.app.vault.on("modify", (file) => {
        this.coalescer.schedule(file.path);
      }),
    );
    register(
      this.plugin.app.vault.on("delete", (file) => {
        this.coalescer.cancel(file.path);
        this.emit("vault:delete", file.path);
      }),
    );
    register(
      this.plugin.app.vault.on("rename", (file, oldPath) => {
        this.coalescer.cancel(oldPath);
        void this.emitFile("vault:rename", file.path, oldPath);
      }),
    );
    register(
      this.plugin.app.metadataCache.on("changed", (file, data) => {
        this.emit("metadata:changed", file.path, { etag: contentEtag(data) });
      }),
    );
    register(
      this.plugin.app.metadataCache.on("resolved", () => {
        this.emit("metadata:resolved", "");
      }),
    );
    register(
      this.plugin.app.workspace.on("file-open", (file) => {
        this.emit("workspace:file-open", file?.path ?? "");
      }),
    );
    register(
      this.plugin.app.workspace.on("active-leaf-change", () => {
        this.emit("workspace:active-leaf-change", this.plugin.app.workspace.getActiveFile()?.path ?? "");
      }),
    );
  }

  info(): { port: number; token: string; protocol: 1; bootId: string } {
    return { port: this.port, token: this.token, protocol: 1, bootId: this.bootId };
  }

  replay(since: number, limit: number): { events: BridgeEvent[]; oldestAvailable: number } {
    const values = this.ring.all();
    return {
      events: values.filter((event) => event.seq > since).slice(0, limit),
      oldestAvailable: values[0]?.seq ?? this.sequence + 1,
    };
  }

  shutdown(): void {
    this.coalescer.clear();
    for (const client of this.clients) client.destroy();
    this.clients.clear();
    this.server?.close();
    this.server = null;
    this._port = 0;
  }

  private async emitFile(type: BridgeEventType, path: string, oldPath?: string): Promise<void> {
    try {
      const file = this.plugin.app.vault.getAbstractFileByPath(path);
      const etag = file instanceof TFile ? contentEtag(await this.plugin.app.vault.cachedRead(file)) : undefined;
      this.emit(type, path, {
        ...(oldPath === undefined ? {} : { oldPath }),
        ...(etag === undefined ? {} : { etag }),
      });
    } catch {
      this.emit(type, path, oldPath === undefined ? {} : { oldPath });
    }
  }

  private emit(
    type: BridgeEventType,
    path: string,
    extra: { oldPath?: string; etag?: string } = {},
  ): void {
    const event: BridgeEvent = {
      seq: ++this.sequence,
      bootId: this.bootId,
      ts: Date.now(),
      type,
      path,
      ...extra,
      origin: this.mutations.originFor(path),
    };
    this.ring.push(event);
    const frame = websocketFrame(Buffer.from(JSON.stringify(event), "utf8"));
    for (const client of this.clients) {
      if (!client.destroyed) client.write(frame);
    }
  }

  private handleUpgrade(request: IncomingMessage, socket: Duplex): void {
    if (request.headers.origin !== undefined || !this.validHost(request.headers.host)) {
      rejectUpgrade(socket, "403 Forbidden");
      return;
    }
    const upgrade = request.headers.upgrade;
    const connection = request.headers.connection;
    const key = request.headers["sec-websocket-key"];
    if (
      typeof upgrade !== "string" ||
      upgrade.toLowerCase() !== "websocket" ||
      typeof connection !== "string" ||
      !connection.toLowerCase().split(/\s*,\s*/).includes("upgrade") ||
      typeof key !== "string" ||
      request.headers["sec-websocket-version"] !== "13"
    ) {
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
    const accept = createHash("sha1").update(`${key}${WEBSOCKET_GUID}`).digest("base64");
    socket.write(
      "HTTP/1.1 101 Switching Protocols\r\n" +
        "Upgrade: websocket\r\n" +
        "Connection: Upgrade\r\n" +
        `Sec-WebSocket-Accept: ${accept}\r\n\r\n`,
    );
    this.clients.add(socket);
    socket.on("close", () => this.clients.delete(socket));
    socket.on("error", () => this.clients.delete(socket));
    this.consumeClientFrames(socket);
  }

  private validHost(host: string | undefined): boolean {
    if (host === undefined) return false;
    const match = /^(127\.0\.0\.1|localhost)(?::(\d+))?$/.exec(host.toLowerCase());
    if (match === null) return false;
    const statedPort = match[2];
    return statedPort === undefined || Number(statedPort) === this.port;
  }

  private consumeClientFrames(socket: Duplex): void {
    let buffered = Buffer.alloc(0);
    socket.on("data", (chunk: Buffer) => {
      buffered = Buffer.concat([buffered, chunk]);
      if (buffered.length > 65_536) {
        socket.destroy();
        return;
      }
      while (buffered.length >= 2) {
        const second = buffered[1] ?? 0;
        if ((second & 0x80) === 0) {
          socket.destroy();
          return;
        }
        let payloadLength = second & 0x7f;
        let offset = 2;
        if (payloadLength === 126) {
          if (buffered.length < 4) return;
          payloadLength = buffered.readUInt16BE(2);
          offset = 4;
        } else if (payloadLength === 127) {
          if (buffered.length < 10) return;
          const longLength = buffered.readBigUInt64BE(2);
          if (longLength > 65_536n) {
            socket.destroy();
            return;
          }
          payloadLength = Number(longLength);
          offset = 10;
        }
        if (buffered.length < offset + 4 + payloadLength) return;
        const opcode = (buffered[0] ?? 0) & 0x0f;
        const mask = buffered.subarray(offset, offset + 4);
        const payload = Buffer.from(buffered.subarray(offset + 4, offset + 4 + payloadLength));
        for (let index = 0; index < payload.length; index += 1) {
          payload[index] = (payload[index] ?? 0) ^ (mask[index % 4] ?? 0);
        }
        buffered = buffered.subarray(offset + 4 + payloadLength);
        if (opcode === 0x8) {
          socket.end(websocketFrame(Buffer.alloc(0), 0x8));
          return;
        }
        if (opcode === 0x9) socket.write(websocketFrame(payload, 0xa));
      }
    });
  }
}
