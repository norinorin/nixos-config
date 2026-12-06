#!/usr/bin/env bash
VER="$(nix eval --raw "$REPO_ROOT#sunbird.version" 2>/dev/null)"
BIN="/nix/store/$(ls /nix/store | grep -m1 -E -- "^[a-z0-9]+-sunbird-${VER}-extracted$")/usr/bin/discord-phoenix"
nix shell nixpkgs#python3 -c python3 - "$BIN" <<'PY'
import re, struct, sys

data = open(sys.argv[1], "rb").read()
e_phoff, e_shoff = struct.unpack_from("<QQ", data, 32)
e_phentsize, e_phnum, e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHHHH", data, 54)

loads = [
    (p[2], p[3], p[5])
    for i in range(e_phnum)
    if (p := struct.unpack_from("<IIQQQQQQ", data, e_phoff + i * e_phentsize))[0] == 1
]
shstr_off = struct.unpack_from("<Q", data, e_shoff + e_shstrndx * e_shentsize + 24)[0]
for i in range(e_shnum):
    sh_name, _, _, sh_addr, sh_off, sh_size = struct.unpack_from("<IIQQQQ", data, e_shoff + i * e_shentsize)
    if data[shstr_off + sh_name:data.find(b"\x00", shstr_off + sh_name)] == b".text":
        text_vma, text_off, text_sz = sh_addr, sh_off, sh_size
        break

str_off = data.find(b"video: GStreamer has no http(s) source plugin (souphttpsrc)")
str_vma = next(str_off - off + vaddr for off, vaddr, sz in loads if off <= str_off < off + sz)

text = data[text_off:text_off + text_sz]
lea_vma = next(
    text_vma + m.start()
    for m in re.finditer(b"[\x48\x4c]\x8d[\x05\x0d\x15\x1d\x25\x2d\x35\x3d]", text)
    if text_vma + m.start() + 7 + struct.unpack_from("<i", text, m.start() + 3)[0] == str_vma
)

win_start = lea_vma - text_vma - 0x70
for m in re.finditer(b"\x0f\x84", text[win_start:lea_vma - text_vma]):
    j = win_start + m.start()
    disp = struct.unpack_from("<i", text, j + 2)[0]
    if disp < 0:
        print(f"target_vma = {hex(text_vma + j)}")
        print(f'orig = bytes.fromhex("{text[j:j + 6].hex()}")')
        print(f'patch = bytes.fromhex("{(struct.pack("<Bi", 0xe9, disp + 1) + b"\x90").hex()}")')
PY
