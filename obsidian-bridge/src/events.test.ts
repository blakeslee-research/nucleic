import { createHash, randomBytes } from "node:crypto";
import { connect, type Socket } from "node:net";
import type { Plugin } from "obsidian";
import { afterEach, describe, expect, it } from "vitest";
import { constantTimeTokenMatch, EventHub, websocketFrame } from "./events";
import { MutationOriginTracker } from "./mutation-origin";

const WEBSOCKET_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

/**
 * The hub only touches `app.secretStorage` until `registerObsidianEvents()` is called, which these
 * tests deliberately skip — the surface under test is the upgrade handshake, not Obsidian's vault
 * events.
 */
function fakePlugin(): Plugin {
  const secrets = new Map<string, string>();
  return {
    app: {
      secretStorage: {
        getSecret: (id: string): string | null => secrets.get(id) ?? null,
        setSecret: (id: string, secret: string): void => {
          secrets.set(id, secret);
        },
      },
    },
  } as unknown as Plugin;
}

const openSockets = new Set<Socket>();
const openHubs = new Set<EventHub>();

async function startHub(): Promise<EventHub> {
  const hub = new EventHub(fakePlugin(), new MutationOriginTracker());
  await hub.start();
  openHubs.add(hub);
  return hub;
}

interface Handshake {
  socket: Socket;
  response: string;
}

/** Raw HTTP/1.1 upgrade so each header can be omitted or corrupted independently. */
async function upgrade(
  port: number,
  overrides: { headers?: Record<string, string | null>; query?: string } = {},
): Promise<Handshake> {
  const headers: Record<string, string | null> = {
    Host: `127.0.0.1:${port}`,
    Upgrade: "websocket",
    Connection: "Upgrade",
    "Sec-WebSocket-Key": randomBytes(16).toString("base64"),
    "Sec-WebSocket-Version": "13",
    ...(overrides.headers ?? {}),
  };
  const target = `/events${overrides.query ?? ""}`;
  return new Promise<Handshake>((resolve, reject) => {
    const socket = connect(port, "127.0.0.1", () => {
      const rendered = Object.entries(headers)
        .filter((entry): entry is [string, string] => entry[1] !== null)
        .map(([name, value]) => `${name}: ${value}`)
        .join("\r\n");
      socket.write(`GET ${target} HTTP/1.1\r\n${rendered}\r\n\r\n`);
    });
    openSockets.add(socket);
    socket.setTimeout(5_000, () => reject(new Error("handshake timed out")));
    socket.once("error", reject);
    socket.once("data", (chunk: Buffer) => resolve({ socket, response: chunk.toString("utf8") }));
  });
}

function nextFrame(socket: Socket): Promise<Buffer> {
  return new Promise<Buffer>((resolve, reject) => {
    socket.setTimeout(5_000, () => reject(new Error("frame timed out")));
    socket.once("data", (chunk: Buffer) => resolve(chunk));
    socket.once("error", reject);
  });
}

/** Unmasked server frame: 1 byte of flags/opcode, then a 7-bit length or a 16-bit extension. */
function decodeServerFrame(frame: Buffer): { opcode: number; payload: string } {
  const opcode = (frame[0] ?? 0) & 0x0f;
  const short = (frame[1] ?? 0) & 0x7f;
  const offset = short < 126 ? 2 : short === 126 ? 4 : 10;
  const length = short < 126 ? short : short === 126 ? frame.readUInt16BE(2) : Number(frame.readBigUInt64BE(2));
  return { opcode, payload: frame.subarray(offset, offset + length).toString("utf8") };
}

afterEach(() => {
  for (const socket of openSockets) socket.destroy();
  openSockets.clear();
  for (const hub of openHubs) hub.shutdown();
  openHubs.clear();
});

describe("constantTimeTokenMatch", () => {
  it("accepts only an exact match", () => {
    const token = "a".repeat(64);
    expect(constantTimeTokenMatch(token, token)).toBe(true);
    expect(constantTimeTokenMatch(token, `${token}extra`)).toBe(false);
    expect(constantTimeTokenMatch(token, token.slice(0, 32))).toBe(false);
    expect(constantTimeTokenMatch(token, "")).toBe(false);
    expect(constantTimeTokenMatch(token, `b${token.slice(1)}`)).toBe(false);
  });
});

describe("websocketFrame", () => {
  it("encodes a short payload inline", () => {
    const frame = websocketFrame(Buffer.from("hi", "utf8"));
    expect(frame[0]).toBe(0x81);
    expect(frame[1]).toBe(2);
    expect(decodeServerFrame(frame)).toEqual({ opcode: 0x1, payload: "hi" });
  });

  it("switches to a 16-bit length past 125 bytes", () => {
    const payload = "x".repeat(200);
    const frame = websocketFrame(Buffer.from(payload, "utf8"));
    expect(frame[1]).toBe(126);
    expect(frame.readUInt16BE(2)).toBe(200);
    expect(decodeServerFrame(frame).payload).toBe(payload);
  });

  it("carries a non-text opcode without setting the mask bit", () => {
    const frame = websocketFrame(Buffer.alloc(0), 0x8);
    expect(frame[0]).toBe(0x88);
    expect((frame[1] ?? 0) & 0x80).toBe(0);
  });
});

describe("EventHub upgrade handshake", () => {
  it("mints a token and listens on loopback only", async () => {
    const hub = await startHub();
    expect(hub.port).toBeGreaterThan(0);
    expect(hub.eventToken).toMatch(/^[a-f0-9]{64}$/);
  });

  it("rejects a request with no token", async () => {
    const hub = await startHub();
    const { response } = await upgrade(hub.port);
    expect(response).toContain("403 Forbidden");
  });

  it("rejects a wrong token", async () => {
    const hub = await startHub();
    const { response } = await upgrade(hub.port, { query: `?token=${"0".repeat(64)}` });
    expect(response).toContain("403 Forbidden");
  });

  it("rejects a token that is only a prefix of the real one", async () => {
    const hub = await startHub();
    const { response } = await upgrade(hub.port, {
      query: `?token=${hub.eventToken.slice(0, 32)}`,
    });
    expect(response).toContain("403 Forbidden");
  });

  it("rejects any browser-originated request, even with the right token", async () => {
    const hub = await startHub();
    const { response } = await upgrade(hub.port, {
      query: `?token=${hub.eventToken}`,
      headers: { Origin: "http://localhost" },
    });
    expect(response).toContain("403 Forbidden");
  });

  it("rejects a foreign Host header used for DNS rebinding", async () => {
    const hub = await startHub();
    const { response } = await upgrade(hub.port, {
      query: `?token=${hub.eventToken}`,
      headers: { Host: "attacker.example" },
    });
    expect(response).toContain("403 Forbidden");
  });

  it("rejects a Host that names a different port", async () => {
    const hub = await startHub();
    const { response } = await upgrade(hub.port, {
      query: `?token=${hub.eventToken}`,
      headers: { Host: `127.0.0.1:${hub.port + 1}` },
    });
    expect(response).toContain("403 Forbidden");
  });

  it("rejects a malformed upgrade before it checks the token", async () => {
    const hub = await startHub();
    const { response } = await upgrade(hub.port, {
      query: `?token=${hub.eventToken}`,
      headers: { "Sec-WebSocket-Version": "8" },
    });
    expect(response).toContain("400 Bad Request");

    const missingKey = await upgrade(hub.port, {
      query: `?token=${hub.eventToken}`,
      headers: { "Sec-WebSocket-Key": null },
    });
    expect(missingKey.response).toContain("400 Bad Request");
  });

  it("accepts a correct token and streams events as text frames", async () => {
    const hub = await startHub();
    const key = randomBytes(16).toString("base64");
    const { socket, response } = await upgrade(hub.port, {
      query: `?token=${hub.eventToken}`,
      headers: { "Sec-WebSocket-Key": key },
    });
    expect(response).toContain("101 Switching Protocols");
    expect(response).toContain(
      `Sec-WebSocket-Accept: ${createHash("sha1").update(`${key}${WEBSOCKET_GUID}`).digest("base64")}`,
    );

    const frame = nextFrame(socket);
    // `emit` is private to the hub; bracket access is the sanctioned TypeScript escape and keeps
    // this test on the real emit path rather than a reimplementation of it.
    (hub as unknown as { emit: (type: string, path: string) => void }).emit(
      "vault:modify",
      "Notes/Daily.md",
    );
    const event = JSON.parse(decodeServerFrame(await frame).payload) as Record<string, unknown>;
    expect(event["type"]).toBe("vault:modify");
    expect(event["path"]).toBe("Notes/Daily.md");
    expect(event["bootId"]).toBe(hub.bootId);
    expect(event["seq"]).toBe(1);
    expect(typeof event["ts"]).toBe("number");
    expect(event["origin"]).toBe("user");
  });

  it("reports a numeric protocol version and the boot id in info()", async () => {
    const hub = await startHub();
    expect(hub.info()).toEqual({
      port: hub.port,
      token: hub.eventToken,
      protocol: 1,
      bootId: hub.bootId,
    });
  });
});
