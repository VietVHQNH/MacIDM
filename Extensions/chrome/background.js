// Lướt background service worker (Manifest V3).
// - Detects media requests (video files, HLS/DASH playlists) per tab.
// - Sends downloads to the native host `com.luot.host`, which queues them for the app.
// - Optionally takes over browser downloads of listed file types.

const HOST = "com.luot.host";
const MEDIA_EXT = /\.(mp4|m4v|webm|mkv|mov|flv|m3u8|mpd|mp3|m4a|aac|ogg)(\?|#|$)/i;
const SEGMENT_EXT = /\.(ts|m4s|cmfv|cmfa)(\?|#|$)/i;
const MEDIA_TYPES = /^(video\/|audio\/|application\/(vnd\.apple\.mpegurl|x-mpegurl|dash\+xml))/i;
const TAKE_OVER = /\.(zip|rar|7z|tar|gz|dmg|pkg|iso|exe|msi|pdf|mp4|mkv|mov|avi|webm|mp3|flac|wav)(\?|#|$)/i;
const MIN_TAKEOVER_BYTES = 1024 * 1024;

// MV3 service workers are stopped after ~30 s idle, so detections live in chrome.storage.session,
// not in memory. Writes are chained so concurrent requests never overwrite each other.
let chain = Promise.resolve();
const keyOf = (tabId) => `tab:${tabId}`;

function update(tabId, fn) {
  chain = chain.then(async () => {
    const k = keyOf(tabId);
    const cur = (await chrome.storage.session.get(k))[k] || { items: {}, stats: {} };
    const next = fn(cur) || cur;
    await chrome.storage.session.set({ [k]: next });
    const n = Object.values(next.items).filter((i) => i.kind !== "segment" && !i.hidden).length;
    chrome.action.setBadgeText({ tabId, text: n ? String(n) : "" }).catch(() => {});
    chrome.action.setBadgeBackgroundColor({ tabId, color: "#2f6fed" }).catch(() => {});
  }).catch(() => {});
  return chain;
}

async function readTab(tabId) {
  await chain;
  const k = keyOf(tabId);
  return (await chrome.storage.session.get(k))[k] || { items: {}, stats: {} };
}

function kindOf(url, type) {
  if (/\.m3u8(\?|#|$)/i.test(url) || /mpegurl/i.test(type || "")) return "hls";
  if (/\.mpd(\?|#|$)/i.test(url) || /dash\+xml/i.test(type || "")) return "dash";
  if (SEGMENT_EXT.test(url)) return "segment";
  return "file";
}

// ---- YouTube / Google video (adaptive streams over MSE) ----
// The player fetches audio and video as separate itag streams from *.googlevideo.com/videoplayback
// in many small range requests. A direct link is the same URL without the range-related params.
const ITAG_LABEL = {
  18: "360p", 22: "720p", 37: "1080p", 133: "240p", 134: "360p", 135: "480p", 136: "720p", 137: "1080p",
  160: "144p", 242: "240p", 243: "360p", 244: "480p", 247: "720p", 248: "1080p", 271: "1440p", 313: "2160p",
  264: "1440p", 266: "2160p", 298: "720p60", 299: "1080p60", 302: "720p60", 303: "1080p60",
  139: "48 kbps", 140: "128 kbps", 141: "256 kbps", 249: "50 kbps", 250: "70 kbps", 251: "160 kbps",
};

function parseGoogleVideo(d) {
  let u;
  try { u = new URL(d.url); } catch { return null; }
  if (!/\.googlevideo\.com$/i.test(u.hostname) || !u.pathname.startsWith("/videoplayback")) return null;
  const q = u.searchParams;
  const mime = q.get("mime") || "";
  const itag = q.get("itag") || "";
  const direct = new URL(u);
  for (const p of ["range", "rn", "rbuf", "alr", "cpn", "ump", "srfvp"]) direct.searchParams.delete(p);
  const isAudio = mime.startsWith("audio/");
  const label = ITAG_LABEL[itag] || (itag ? `itag ${itag}` : "");
  return {
    id: `yt:${q.get("id") || u.hostname}:${itag}:${mime}`,
    url: direct.toString(),
    kind: "yt",
    media: isAudio ? "audio" : mime.startsWith("video/") ? "video" : "unknown",
    mime, itag, label,
    size: Number(q.get("clen") || 0),
    // SABR requests are POSTs whose body holds the stream selection: no direct URL can be derived.
    sabr: d.method !== "GET" || q.get("sabr") === "1",
    method: d.method,
  };
}

function onRequest(d) {
  if (d.tabId < 0) return;
  const yt = parseGoogleVideo(d);
  if (yt) {
    update(d.tabId, (cur) => {
      const st = (cur.stats.ytTotal = (cur.stats.ytTotal || 0) + 1);
      cur.stats[`yt${d.method}`] = (cur.stats[`yt${d.method}`] || 0) + 1;
      if (!cur.items[yt.id]) cur.items[yt.id] = { ...yt, time: Date.now() };
      return cur;
    });
  }
}

chrome.webRequest.onBeforeRequest.addListener(onRequest, { urls: ["*://*.googlevideo.com/videoplayback*"] });

chrome.webRequest.onHeadersReceived.addListener(
  (d) => {
    if (d.method !== "GET" || d.tabId < 0 || d.statusCode >= 400) return;
    if (/\.googlevideo\.com$/i.test(new URL(d.url).hostname)) return; // handled above
    const type = (d.responseHeaders || []).find((h) => h.name.toLowerCase() === "content-type")?.value || "";
    const len = Number((d.responseHeaders || []).find((h) => h.name.toLowerCase() === "content-length")?.value || 0);
    if (!MEDIA_EXT.test(d.url) && !SEGMENT_EXT.test(d.url) && !MEDIA_TYPES.test(type)) return;
    update(d.tabId, (cur) => {
      if (!cur.items[d.url]) cur.items[d.url] = { id: d.url, url: d.url, kind: kindOf(d.url, type), type, size: len, time: Date.now() };
      return cur;
    });
  },
  { urls: ["<all_urls>"] },
  ["responseHeaders"]
);

chrome.tabs.onRemoved.addListener((id) => chrome.storage.session.remove(keyOf(id)));
chrome.tabs.onUpdated.addListener((id, info) => {
  // A new page load resets the list; YouTube's in-page navigation (pushState) keeps it.
  if (info.status === "loading" && info.url) update(id, () => ({ items: {}, stats: {} }));
});

async function cookieHeader(url) {
  try {
    const cookies = await chrome.cookies.getAll({ url });
    return cookies.map((c) => `${c.name}=${c.value}`).join("; ");
  } catch {
    return "";
  }
}

function callHost(message) {
  return new Promise((resolve) => {
    chrome.runtime.sendNativeMessage(HOST, message, (res) => {
      if (chrome.runtime.lastError) resolve({ ok: false, error: chrome.runtime.lastError.message });
      else resolve(res);
    });
  });
}

async function sendToLuot({ url, kind, fileName, pageURL, userAgent }) {
  const headers = {};
  const cookie = await cookieHeader(url);
  if (cookie) headers.Cookie = cookie;
  headers["User-Agent"] = userAgent || navigator.userAgent;
  // HLS: carry on when a few segments are gone from the server (the app reports how many).
  return callHost({ action: "download", url, kind: kind === "hls" ? "hls" : "file", fileName, pageURL, headers, skipMissing: kind === "hls" });
}

// Popup API.
chrome.runtime.onMessage.addListener((msg, _sender, reply) => {
  (async () => {
    if (msg.type === "list") {
      const tab = await readTab(msg.tabId);
      const items = Object.values(tab.items).filter((i) => i.kind !== "segment");
      reply({ items: items.sort((a, b) => b.time - a.time), stats: tab.stats, ping: await callHost({ action: "ping" }) });
    } else if (msg.type === "download") {
      reply(await sendToLuot(msg));
    } else {
      reply({ ok: false });
    }
  })();
  return true; // async reply
});

// Context menu on links / media elements.
chrome.runtime.onInstalled.addListener(() => {
  chrome.contextMenus.create({ id: "luot-link", title: "Tải bằng Lướt", contexts: ["link", "video", "audio"] });
});
chrome.contextMenus.onClicked.addListener((info, tab) => {
  const url = info.linkUrl || info.srcUrl;
  if (url) sendToLuot({ url, kind: kindOf(url), pageURL: info.pageUrl || tab?.url });
});

// Take over ordinary browser downloads of known file types.
chrome.downloads.onCreated.addListener(async (item) => {
  const { takeover = true } = await chrome.storage.local.get("takeover");
  if (!takeover) return;
  const url = item.finalUrl || item.url;
  if (!/^https?:/i.test(url)) return;
  if (!TAKE_OVER.test(url) && !TAKE_OVER.test(item.filename || "")) return;
  if (item.fileSize > 0 && item.fileSize < MIN_TAKEOVER_BYTES) return;
  const res = await sendToLuot({ url, kind: kindOf(url), pageURL: item.referrer });
  if (res && res.ok) {
    chrome.downloads.cancel(item.id, () => chrome.downloads.erase({ id: item.id }));
  } // if the app isn't reachable the browser keeps its own download
});
