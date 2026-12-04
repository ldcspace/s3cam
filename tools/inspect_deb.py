# -*- coding: utf-8 -*-
"""解 .deb（ar 容器）→ data.tar.lzma → tar，列出包内路径并检查 dylib 架构。"""
import io
import lzma
import os
import struct
import sys
import tarfile


def read_ar(path):
    """读 ar 归档，返回 {成员名: bytes}"""
    out = {}
    with open(path, "rb") as f:
        if f.read(8) != b"!<arch>\n":
            raise ValueError("not an ar archive")
        while True:
            hdr = f.read(60)
            if len(hdr) < 60:
                break
            name = hdr[0:16].decode("utf-8", "replace").strip().rstrip("/")
            size = int(hdr[48:58].decode().strip())
            data = f.read(size)
            if size % 2:
                f.read(1)
            out[name] = data
    return out


def macho_arches(blob):
    """返回 Mach-O 里的架构列表。支持 fat 与 thin。"""
    magic = struct.unpack(">I", blob[:4])[0]
    names = {0x0100000C: "arm64", 0x0200000C: "arm64e"}
    if magic in (0xCAFEBABE, 0xCAFEBABF):          # fat
        n = struct.unpack(">I", blob[4:8])[0]
        res = []
        for i in range(n):
            off = 8 + i * 20
            cputype, cpusub, _off, _sz, _align = struct.unpack(">IIIII", blob[off:off + 20])
            nm = names.get(cputype, hex(cputype))
            if nm == "arm64" and cpusub == 2:
                nm = "arm64e"
            res.append(f"{nm}(sub={cpusub})")
        return res
    if magic in (0xFEEDFACF, 0xCFFAEDFE, 0xFEEDFACE):
        cputype = struct.unpack("<I" if magic == 0xCFFAEDFE else ">I", blob[4:8])[0]
        cpusub = struct.unpack("<I" if magic == 0xCFFAEDFE else ">I", blob[8:12])[0]
        nm = names.get(cputype, hex(cputype))
        if nm == "arm64" and cpusub == 2:
            nm = "arm64e"
        return [f"{nm}(sub={cpusub}) thin"]
    return [f"unknown magic {hex(magic)}"]


def main(path):
    print(f"\n{'='*70}\n{os.path.basename(path)}  ({os.path.getsize(path)/1024:.1f} KB)\n{'='*70}")
    members = read_ar(path)
    print("ar members:", ", ".join(members.keys()))

    data = members.get("data.tar.lzma") or members.get("data.tar.xz") or members.get("data.tar.gz")
    if data is None:
        print("no data.tar found"); return
    if "data.tar.lzma" in members:
        raw = lzma.decompress(data)
    elif "data.tar.xz" in members:
        raw = lzma.decompress(data)
    else:
        import gzip
        raw = gzip.decompress(data)

    tf = tarfile.open(fileobj=io.BytesIO(raw))
    files = [m for m in tf.getmembers() if m.isfile()]
    for m in files:
        print(f"  {m.size:>8}  {m.name}")

    for m in files:
        if m.name.endswith(".dylib"):
            blob = tf.extractfile(m).read()
            print(f"\n  arch of {os.path.basename(m.name)}: {', '.join(macho_arches(blob))}")

    # 顺带把 plist 内容打出来，确认 Filter 写对了
    for m in files:
        if m.name.endswith(".plist") and "MobileSubstrate" in m.name:
            print(f"\n  --- {m.name} ---")
            print("  " + tf.extractfile(m).read().decode("utf-8", "replace").replace("\n", "\n  "))


if __name__ == "__main__":
    for p in sys.argv[1:]:
        main(p)
