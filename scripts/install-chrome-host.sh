#!/usr/bin/env bash
# macOS: builds Lướt, installs the native messaging host for Chrome, and prints how to load the extension.
set -euo pipefail
cd "$(dirname "$0")/.."
EXT_ID="mbilcnhejmkgoifbkldmfkcmipkkdloc"   # fixed by the "key" field in Extensions/chrome/manifest.json
DEST="$HOME/Library/Application Support/Luot/bin"

swift build -c release
mkdir -p "$DEST"
cp .build/release/luot-host .build/release/luot "$DEST/"

for dir in "Google/Chrome" "Google/Chrome Beta" "Chromium" "BraveSoftware/Brave-Browser" "Microsoft Edge"; do
  base="$HOME/Library/Application Support/$dir"
  [ -d "$base" ] || continue
  mkdir -p "$base/NativeMessagingHosts"
  cat > "$base/NativeMessagingHosts/com.luot.host.json" <<JSON
{
  "name": "com.luot.host",
  "description": "Lướt native messaging host",
  "path": "$DEST/luot-host",
  "type": "stdio",
  "allowed_origins": ["chrome-extension://$EXT_ID/"]
}
JSON
  echo "Đã cài host cho: $dir"
done

cat <<MSG

Bước tiếp theo:
1. Mở chrome://extensions, bật 'Chế độ cho nhà phát triển', bấm 'Tải tiện ích đã giải nén' và chọn:
   $(pwd)/Extensions/chrome
2. Chạy trình tải (giữ cửa sổ này mở):  "$DEST/luot" serve -o ~/Downloads
3. Mở một trang có video, bấm biểu tượng Lướt trên thanh công cụ và bấm 'Tải'.
MSG
