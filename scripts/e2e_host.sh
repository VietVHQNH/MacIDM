#!/usr/bin/env bash
# End-to-end check of the native messaging host + `luot serve`: a message in the Chrome
# native-messaging format queues a download that the daemon then completes.
set -euo pipefail
BIN="${BIN:-.build/debug}"
WORK="$(mktemp -d)"
trap 'kill $SERVER 2>/dev/null || true; rm -rf "$WORK"' EXIT
mkdir -p "$WORK/srv" "$WORK/out"
head -c $((6 * 1024 * 1024)) /dev/urandom > "$WORK/srv/video.mp4"
${PY:-python3} "$(dirname "$0")/range_server.py" "$WORK/srv" 8767 $((4 * 1024 * 1024)) &
SERVER=$!
sleep 1
export LUOT_JOBS_DIR="$WORK/jobs"

${PY:-python3} - "$BIN/luot-host" <<'PY' | tee "$WORK/host.out"
import json, struct, subprocess, sys
p = subprocess.Popen([sys.argv[1]], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
def call(m):
    b = json.dumps(m).encode()
    p.stdin.write(struct.pack('<I', len(b)) + b); p.stdin.flush()
    n = struct.unpack('<I', p.stdout.read(4))[0]
    return json.loads(p.stdout.read(n))
print("ping:", call({"action": "ping"}))
print("bad url:", call({"action": "download", "url": "file:///etc/passwd"}))
r = call({"action": "download", "url": "http://127.0.0.1:8767/video.mp4",
          "pageURL": "http://127.0.0.1:8767/page.html", "headers": {"Cookie": "a=b"}})
print("queued:", r)
open(sys.argv[1] + ".id", "w").write(r["id"])
PY
ID=$(cat "$BIN/luot-host.id"); rm -f "$BIN/luot-host.id"
grep -q "'ok': False" "$WORK/host.out" && echo "  URL xấu bị từ chối" || { echo "  KHÔNG từ chối URL xấu"; exit 1; }

"$BIN/luot" serve -o "$WORK/out" --once | tail -2
cmp -s "$WORK/srv/video.mp4" "$WORK/out/video.mp4" && echo "  file tải xong đúng từng byte" || { echo "  SAI"; exit 1; }
grep -q '"state":"done"' "$LUOT_JOBS_DIR/status/$ID.json" && echo "  trạng thái done" || { echo "  thiếu trạng thái"; exit 1; }
