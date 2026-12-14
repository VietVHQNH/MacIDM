# Lướt

Trình tải tăng tốc cho macOS: tải đa luồng bằng phân đoạn động (HTTP Range), tạm dừng và tải tiếp, bắt link từ trình duyệt.

## Hiện có
- `LuotCore`: lõi tải phân đoạn động, resume, tự thử lại, giới hạn tốc độ.
- `luot`: công cụ dòng lệnh để thử lõi tải.

```sh
swift build
.build/debug/luot <url> -o ~/Downloads -n 8      # Ctrl+C để tạm dừng, chạy lại để tải tiếp
swift test
bash scripts/e2e.sh                              # đo tốc độ 1 vs 8 kết nối và kiểm tra resume
```

## Video HLS
```sh
.build/debug/luot https://example.com/video/index.m3u8 --list    # liệt kê chất lượng
.build/debug/luot https://example.com/video/index.m3u8 -v 1      # chọn chất lượng số 1 (0 = cao nhất)
```
Hỗ trợ AES-128, `EXT-X-MAP` (fMP4), `EXT-X-BYTERANGE`. Chưa hỗ trợ luồng trực tiếp, SAMPLE-AES, DRM.

## Extension Chrome
Trên macOS chạy `bash scripts/install-chrome-host.sh` và làm theo hướng dẫn in ra. Extension nằm ở `Extensions/chrome`, giao tiếp với `luot-host` qua native messaging; `luot serve` nhận việc và tải về `~/Downloads`.
Kiểm thử luồng này: `bash scripts/e2e_host.sh`.
