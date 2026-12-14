// Offline test of Extensions/chrome/background.js with a stubbed `chrome` API (no browser needed).
const fs = require("fs");
const vm = require("vm");
const assert = require("assert");

const store = {};
const listeners = {};
const reg = (name) => ({ addListener: (fn) => (listeners[name] = fn) });
const chromeStub = {
  storage: {
    session: {
      get: async (k) => (k in store ? { [k]: JSON.parse(JSON.stringify(store[k])) } : {}),
      set: async (o) => Object.assign(store, JSON.parse(JSON.stringify(o))),
      remove: async (k) => delete store[k],
    },
    local: { get: async () => ({}) },
  },
  action: { setBadgeText: async () => {}, setBadgeBackgroundColor: async () => {} },
  webRequest: { onBeforeRequest: reg("before"), onHeadersReceived: reg("headers") },
  tabs: { onRemoved: reg("removed"), onUpdated: reg("updated") },
  runtime: { onMessage: reg("message"), onInstalled: reg("installed"), sendNativeMessage: (h, m, cb) => cb({ ok: true }), lastError: null },
  contextMenus: { create() {}, onClicked: reg("menu") },
  downloads: { onCreated: reg("dl") },
  cookies: { getAll: async () => [] },
};
vm.runInNewContext(fs.readFileSync(__dirname + "/../Extensions/chrome/background.js", "utf8"),
  { chrome: chromeStub, URL, navigator: { userAgent: "test" }, console, Promise });

(async () => {
  const yt = "https://rr3---sn-x.googlevideo.com/videoplayback?id=abc&itag=137&mime=video%2Fmp4&clen=5000000&range=0-999&rn=3&rbuf=1";
  const audio = "https://rr3---sn-x.googlevideo.com/videoplayback?id=abc&itag=140&mime=audio%2Fmp4&clen=900000&range=0-99";
  const post = "https://rr3---sn-x.googlevideo.com/videoplayback?id=zzz&itag=299&mime=video%2Fmp4&sabr=1";
  // Many range requests for the same stream must collapse into one item.
  for (let i = 0; i < 5; i++) listeners.before({ tabId: 7, url: yt + i, method: "GET" });
  listeners.before({ tabId: 7, url: audio, method: "GET" });
  listeners.before({ tabId: 7, url: post, method: "POST" });
  listeners.headers({ tabId: 7, method: "GET", statusCode: 200, url: "https://cdn.example.com/v/index.m3u8",
    responseHeaders: [{ name: "Content-Type", value: "application/vnd.apple.mpegurl" }] });
  listeners.headers({ tabId: 7, method: "GET", statusCode: 200, url: "https://cdn.example.com/v/seg1.ts", responseHeaders: [] });

  let reply;
  await new Promise((res) => { listeners.message({ type: "list", tabId: 7 }, null, (r) => { reply = r; res(); }); });
  const by = Object.fromEntries(reply.items.map((i) => [i.id, i]));
  const ids = Object.keys(by);
  assert.strictEqual(reply.items.length, 4, `items: ${ids}`);             // yt video, yt audio, sabr, m3u8 (segment hidden)
  assert.strictEqual(by["yt:abc:137:video/mp4"].label, "1080p");
  assert.ok(!by["yt:abc:137:video/mp4"].url.includes("range="), "range stripped");
  assert.ok(!by["yt:abc:137:video/mp4"].url.includes("rn="), "rn stripped");
  assert.strictEqual(by["yt:abc:140:audio/mp4"].media, "audio");
  assert.strictEqual(by["yt:zzz:299:video/mp4"].sabr, true);
  assert.strictEqual(reply.stats.ytGET, 6);
  assert.strictEqual(reply.stats.ytPOST, 1);
  assert.strictEqual(by["https://cdn.example.com/v/index.m3u8"].kind, "hls");

  // A new page load clears the list.
  listeners.updated(7, { status: "loading", url: "https://example.com/" });
  await new Promise((res) => { listeners.message({ type: "list", tabId: 7 }, null, (r) => { reply = r; res(); }); });
  assert.strictEqual(reply.items.length, 0);
  console.log("extension tests ok");
})().catch((e) => { console.error(e); process.exit(1); });
