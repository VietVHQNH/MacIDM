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

/** tabId -> Map(url -> item) */
const found = new Map();

function kindOf(url, type) {
  if (/\.m3u8(\?|#|$)/i.test(url) || /mpegurl/i.test(type || "")) return "hls";
  if (/\.mpd(\?|#|$)/i.test(url) || /dash\+xml/i.test(type || "")) return "dash";
  if (SEGMENT_EXT.test(url)) return "segment";
  return "file";
}

function remember(tabId, item) {
  if (tabId < 0) return;
  if (!found.has(tabId)) found.set(tabId, new Map());
  const m = found.get(tabId);
  if (m.has(item.url)) return;
  m.set(item.url, item);
  // Keep the badge in sync: count of downloadable items (segments are hidden).
  const n = [...m.values()].filter((i) => i.kind !== "segment").length;
  chrome.action.setBadgeText({ tabId, text: n ? String(n) : "" });
  chrome.action.setBadgeBackgroundColor({ tabId, color: "#2f6fed" });
}

chrome.webRequest.onHeadersReceived.addListener(
  (d) => {
    if (d.method !== "GET" || d.tabId < 0) return;
    const type = (d.responseHeaders || []).find((h) => h.name.toLowerCase() === "content-type")?.value || "";
    const len = Number((d.responseHeaders || []).find((h) => h.name.toLowerCase() === "content-length")?.value || 0);
    if (!MEDIA_EXT.test(d.url) && !SEGMENT_EXT.test(d.url) && !MEDIA_TYPES.test(type)) return;
    if (d.statusCode >= 400) return;
    remember(d.tabId, { url: d.url, kind: kindOf(d.url, type), type, size: len, time: Date.now() });
  },
  { urls: ["<all_urls>"], types: ["xmlhttprequest", "media", "other", "object"] },
  ["responseHeaders"]
);

chrome.tabs.onRemoved.addListener((id) => found.delete(id));
chrome.tabs.onUpdated.addListener((id, info) => {
  if (info.status === "loading" && info.url) {
    found.delete(id);
    chrome.action.setBadgeText({ tabId: id, text: "" });
  }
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
  return callHost({ action: "download", url, kind: kind === "hls" ? "hls" : "file", fileName, pageURL, headers });
}

// Popup API.
chrome.runtime.onMessage.addListener((msg, _sender, reply) => {
  (async () => {
    if (msg.type === "list") {
      const items = [...(found.get(msg.tabId)?.values() || [])].filter((i) => i.kind !== "segment");
      reply({ items: items.sort((a, b) => b.time - a.time), ping: await callHost({ action: "ping" }) });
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
