const $ = (id) => document.getElementById(id);

function human(n) {
  if (!n) return "";
  const u = ["B", "KB", "MB", "GB"];
  let i = 0;
  while (n >= 1024 && i < u.length - 1) { n /= 1024; i++; }
  return n.toFixed(1) + " " + u[i];
}

function nameOf(url) {
  try { return decodeURIComponent(new URL(url).pathname.split("/").pop()) || new URL(url).host; }
  catch { return url; }
}

async function main() {
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  const { takeover = true } = await chrome.storage.local.get("takeover");
  $("takeover").checked = takeover;
  $("takeover").onchange = (e) => chrome.storage.local.set({ takeover: e.target.checked });

  const res = await chrome.runtime.sendMessage({ type: "list", tabId: tab.id });
  $("warn").style.display = res.ping && res.ping.ok ? "none" : "block";
  $("empty").hidden = res.items.length > 0;
  const st = res.stats || {};
  // YouTube's SABR streaming sends the stream choice in a POST body, so there is no link to capture.
  const direct = res.items.filter((i) => !i.sabr);
  if (res.items.length && !direct.length && res.items.every((i) => i.kind === "yt")) {
    $("empty").hidden = false;
    $("empty").textContent = "YouTube dùng giao thức SABR (không có link tải trực tiếp), nên extension chưa tải được video trên trang này.";
  }
  if (st.ytTotal) {
    // Diagnostics: how many YouTube stream requests the extension has seen on this tab.
    $("diag").hidden = false;
    $("diag").textContent = `YouTube: thấy ${st.ytTotal} request (GET ${st.ytGET || 0}, POST ${st.ytPOST || 0})`;
  }

  for (const item of direct) {
    const row = document.createElement("div");
    row.className = "item";
    const meta = document.createElement("div");
    meta.className = "meta";
    const url = document.createElement("div");
    url.className = "url"; url.textContent = nameOf(item.url); url.title = item.url;
    const sub = document.createElement("div");
    sub.className = "sub";
    let label = { hls: "HLS (.m3u8)", dash: "DASH (chưa hỗ trợ tải)", file: "Tệp" }[item.kind] || item.kind;
    if (item.kind === "yt") {
      const what = item.media === "audio" ? "Âm thanh" : item.media === "video" ? "Video (không có tiếng)" : "Luồng";
      label = `YouTube · ${what} ${item.label || ""}`.trim();
      if (item.sabr) label += " · giao thức SABR, chưa tải được";
    }
    sub.textContent = [label, human(item.size)].filter(Boolean).join(" · ");
    meta.append(url, sub);
    const btn = document.createElement("button");
    btn.textContent = "Tải";
    btn.disabled = item.kind === "dash" || item.sabr;
    const ext = /webm/.test(item.mime || "") ? "webm" : item.media === "audio" ? "m4a" : "mp4";
    const title = (tab.title || "video").replace(/ - YouTube$/, "").slice(0, 80).replace(/[\\/:*?"<>|]/g, "_");
    btn.onclick = async () => {
      btn.disabled = true;
      const r = await chrome.runtime.sendMessage({
        type: "download", url: item.url, kind: item.kind, pageURL: tab.url,
        // Stream playlists have no useful file name, so use the page title; plain files keep the server's name.
        fileName: item.kind === "yt" ? `${title} (${item.media === "audio" ? "audio" : item.label || "video"}).${ext}`
          : item.kind === "hls" ? (tab.title || "").slice(0, 80).replace(/[\\/:*?"<>|]/g, "_") : undefined,
      });
      btn.textContent = r && r.ok ? "Đã gửi" : "Lỗi";
    };
    row.append(meta, btn);
    $("list").append(row);
  }
}
main();
