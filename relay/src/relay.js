// Passes sealed messages between a paired iPhone and the Raspberry Pi. It cannot read or change them:
// only the phone and the Pi hold the keys. Nothing is stored.
//
//   GET  /v1/<room>/host  WebSocket opened by the Pi, with its secret as bearer token. room = SHA-256(secret)
//   POST /v1/<room>       One sealed request from the app. The response is the sealed answer of the Pi.
import { DurableObject } from "cloudflare:workers";

const MAX_REQUEST = 8 * 1024;
const REPLY_TIMEOUT = 12_000;
const ID_SIZE = 8;
const BURST = 40;
const PER_SECOND = 5;

const problem = (status, reason) => Response.json({ reason }, { status });

export default {
  async fetch(request, env) {
    const match = new URL(request.url).pathname.match(/^\/v1\/([0-9a-f]{64})(\/host)?$/);
    if (!match) return problem(404, "Not found.");
    const [, room, host] = match;
    if (host) {
      if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") return problem(426, "Use a WebSocket.");
      const secret = request.headers.get("Authorization")?.match(/^Bearer ([0-9a-f]{64})$/)?.[1];
      if (!secret || (await sha256(secret)) !== room) return problem(401, "Invalid secret.");
    } else {
      if (request.method !== "POST") return problem(405, "Use POST.");
      const length = Number(request.headers.get("Content-Length") ?? NaN);
      if (!(length > 0 && length <= MAX_REQUEST)) return problem(413, "Invalid request size.");
    }
    return env.ROOMS.get(env.ROOMS.idFromName(room)).fetch(request);
  },
};

async function sha256(text) {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  return [...new Uint8Array(digest)].map((byte) => byte.toString(16).padStart(2, "0")).join("");
}

export class Room extends DurableObject {
  pending = new Map();
  allowance = BURST;
  refilled = Date.now();

  async fetch(request) {
    return request.method === "POST" ? this.forward(request) : this.accept();
  }

  accept() {
    // A Pi that lost its network reconnects before its old connection times out.
    for (const socket of this.ctx.getWebSockets()) socket.close(4000, "Replaced by a new connection.");
    const [client, server] = Object.values(new WebSocketPair());
    // The object can sleep while the connection stays open.
    this.ctx.acceptWebSocket(server);
    return new Response(null, { status: 101, webSocket: client });
  }

  async forward(request) {
    const now = Date.now();
    this.allowance = Math.min(BURST, this.allowance + ((now - this.refilled) / 1000) * PER_SECOND);
    this.refilled = now;
    if (this.allowance < 1) return problem(429, "Too many requests.");
    this.allowance -= 1;

    const body = new Uint8Array(await request.arrayBuffer());
    const pi = this.ctx.getWebSockets().find((socket) => socket.readyState === WebSocket.OPEN);
    if (!pi) return problem(503, "The Raspberry Pi is not connected.");

    const id = crypto.getRandomValues(new Uint8Array(ID_SIZE));
    const key = id.join();
    const frame = new Uint8Array(ID_SIZE + body.length);
    frame.set(id);
    frame.set(body, ID_SIZE);
    let timer;
    const reply = await new Promise((resolve) => {
      this.pending.set(key, { pi, resolve });
      timer = setTimeout(resolve, REPLY_TIMEOUT);
      try {
        pi.send(frame);
      } catch {
        resolve();
      }
    });
    clearTimeout(timer);
    this.pending.delete(key);
    if (!reply) return problem(504, "The Raspberry Pi did not answer.");
    // The Pi answers with an empty message if it does not accept the sender.
    if (reply.byteLength === 0) return problem(403, "The Raspberry Pi refused the request.");
    return new Response(reply, { headers: { "Content-Type": "application/octet-stream", "Cache-Control": "no-store" } });
  }

  webSocketMessage(socket, message) {
    if (typeof message === "string" || message.byteLength < ID_SIZE) return;
    const waiting = this.pending.get(new Uint8Array(message, 0, ID_SIZE).join());
    if (waiting?.pi === socket) waiting.resolve(message.slice(ID_SIZE));
  }

  webSocketClose(socket) {
    for (const waiting of this.pending.values()) if (waiting.pi === socket) waiting.resolve();
  }

  webSocketError(socket) {
    this.webSocketClose(socket);
  }
}
