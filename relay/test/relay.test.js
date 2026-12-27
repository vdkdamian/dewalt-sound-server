import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import { after, before, test } from "node:test";
import { unstable_dev } from "wrangler";
import WebSocket from "ws";

let worker;
let origin;
before(async () => {
  worker = await unstable_dev("src/relay.js", {
    config: "wrangler.jsonc", logLevel: "error", experimental: { disableExperimentalWarning: true },
  });
  origin = `http://${worker.address}:${worker.port}`;
});
after(() => worker.stop());

function room() {
  const secret = randomBytes(32).toString("hex");
  return { secret, path: "/v1/" + createHash("sha256").update(secret).digest("hex") };
}

function connect({ path, secret }) {
  const socket = new WebSocket(origin.replace("http", "ws") + path + "/host", {
    headers: { Authorization: `Bearer ${secret}` },
  });
  return new Promise((resolve, reject) => socket.once("open", () => resolve(socket)).once("error", reject));
}

const post = (path, body) => fetch(origin + path, { method: "POST", body });

test("passes messages both ways and keeps simultaneous answers apart", async () => {
  const radio = room();
  const pi = await connect(radio);
  const held = [];
  pi.on("message", (frame) => {
    held.push(frame);
    // Answer in reverse order.
    if (held.length === 2) for (const f of held.reverse()) pi.send(Buffer.concat([f.subarray(0, 8), Buffer.from("re:"), f.subarray(8)]));
  });
  const answers = await Promise.all(["a", "b"].map(async (text) => (await post(radio.path, text)).text()));
  assert.deepEqual(answers, ["re:a", "re:b"]);
  pi.close();
});

test("only the owner of the secret can be the Pi", async () => {
  const radio = room();
  await assert.rejects(connect({ path: radio.path, secret: room().secret }), /401/);
  assert.equal((await post(radio.path, "a")).status, 503);
});

test("a new connection replaces the old one, and a refusal is reported", async () => {
  const radio = room();
  const old = await connect(radio);
  const closed = new Promise((resolve) => old.once("close", resolve));
  const pi = await connect(radio);
  pi.on("message", (frame) => pi.send(frame.subarray(0, 8)));
  assert.equal((await post(radio.path, "a")).status, 403);
  old.terminate(); // workerd keeps the closed socket around for ten seconds
  assert.equal(await closed, 4000);
  pi.removeAllListeners("message");
  pi.on("message", () => pi.close());
  assert.equal((await post(radio.path, "a")).status, 504);
});

test("rejects large, unknown and excessive requests", async () => {
  const radio = room();
  assert.equal((await post(radio.path, "a".repeat(8193))).status, 413);
  assert.equal((await fetch(origin + radio.path)).status, 405);
  assert.equal((await post("/v1/other", "a")).status, 404);
  const statuses = await Promise.all(Array.from({ length: 60 }, async () => (await post(radio.path, "a")).status));
  assert.ok(statuses.includes(429));
});
