# PNG fixture generation and IHDR dimension checks for E2E tests.

make_tiny_png() {
  local dest="$1"
  python3 - "$dest" <<'PY'
import struct, sys, zlib
w, h = 24, 24
raw = b"".join(b"\x00" + b"\x00\x71\xe3\xff" * w for _ in range(h))
def chunk(tag, data):
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xffffffff)
ihdr = struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)
png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")
with open(sys.argv[1], "wb") as f:
    f.write(png)
PY
}

check_png_dims() {
  local path="$1" expected_w="$2" min_h="$3"
  python3 - "$path" "$expected_w" "$min_h" <<'PY'
import struct, sys
path, exp_w, min_h = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
with open(path, "rb") as f:
    data = f.read(24)
assert len(data) == 24, "file too short"
assert data[:8] == b"\x89PNG\r\n\x1a\n", "bad PNG signature"
assert data[12:16] == b"IHDR", "missing IHDR"
w, h = struct.unpack(">II", data[16:24])
assert w == exp_w and h >= min_h, f"unexpected dimensions: {w}x{h} (expected {exp_w}x>={min_h})"
print(f"{w}x{h}")
PY
}
