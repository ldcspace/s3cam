"""Fast ADRP/ADD xref scanner for arm64 Mach-O: find code referencing a target address."""
import os, sys, struct
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from machopy2 import MachO

WORK = r"C:\s3re"


def scan(m, targets, span=4):
    """Return {target: [site_addrs]} for adrp+add pairs landing on target."""
    text = m.sections["__text"]
    start, size = text["addr"], text["size"]
    off = text["off"]
    data = m.data
    words = []
    hits = {}
    targets = set(targets)
    for i in range(size // 4):
        w = struct.unpack_from("<I", data, off + i * 4)[0]
        if (w & 0x9F000000) != 0x90000000:
            continue
        rd = w & 0x1F
        immlo = (w >> 29) & 0x3
        immhi = (w >> 5) & 0x7FFFF
        imm = (immhi << 2) | immlo
        if imm & (1 << 20):
            imm -= 1 << 21
        pc = start + i * 4
        page = (pc & ~0xFFF) + (imm << 12)
        # look ahead for add rd, rd, #imm12
        for k in range(1, span + 1):
            if i + k >= size // 4:
                break
            w2 = struct.unpack_from("<I", data, off + (i + k) * 4)[0]
            if (w2 & 0xFF800000) != 0x91000000:
                # also accept "ldr rd, [rd, #imm]" (word) or str
                continue
            rd2 = w2 & 0x1F
            rn2 = (w2 >> 5) & 0x1F
            imm12 = (w2 >> 10) & 0xFFF
            shift = (w2 >> 22) & 1
            if rd2 == rd and rn2 == rd:
                addr = page + (imm12 << (12 if shift else 0))
                if addr in targets:
                    hits.setdefault(addr, []).append(pc)
                break
    return hits


def find_string_addr(m, s, sec_name="__cstring"):
    sec = m.sections[sec_name]
    blob = m.data[sec["off"]:sec["off"] + sec["size"]]
    idx = blob.find(s.encode() + b"\x00")
    if idx < 0:
        return None
    return sec["addr"] + idx


def find_ustring_addr(m, s):
    sec = m.sections["__ustring"]
    blob = m.data[sec["off"]:sec["off"] + sec["size"]]
    idx = blob.find(s.encode("utf-16-le") + b"\x00\x00")
    if idx < 0:
        return None
    return sec["addr"] + idx


if __name__ == "__main__":
    m = MachO(os.path.join(WORK, "target.dylib"))
    names = sys.argv[1:] or ["AVCaptureSession"]
    tg = {}
    for n in names:
        a = find_string_addr(m, n) or find_ustring_addr(m, n)
        if a:
            tg[a] = n
            print("string %-40s @ 0x%x" % (n, a))
        else:
            print("string not found:", n)
    hits = scan(m, list(tg))
    for a, sites in hits.items():
        print("\n=== xrefs to %s (0x%x) ===" % (tg[a], a))
        for s in sites:
            print("   code @ 0x%x" % s)
