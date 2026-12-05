"""Decode every ObjC constant string (CFString) properly: UTF-8 in __cstring or UTF-16LE in __ustring."""
import os, sys, struct
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from machopy2 import MachO

WORK = r"C:\s3re"
m = MachO(os.path.join(WORK, "target.dylib"))
OUT = os.path.join(WORK, "out")
MASK = 0xFFFFFFFFF

ustr = m.sections.get("__ustring")
cstr_sec = m.sections.get("__cstring")


def in_sec(sec, va):
    return sec and sec["addr"] <= va < sec["addr"] + sec["size"]


def read_utf16(va, maxchars=512):
    off = m.va_to_off(va)
    if off is None:
        return None
    raw = bytearray()
    for i in range(maxchars):
        try:
            w = m.data[off + i * 2: off + i * 2 + 2]
        except IndexError:
            break
        if len(w) < 2 or (w[0] == 0 and w[1] == 0):
            break
        raw += w
    return raw.decode("utf-16-le", "replace")


def dec(va):
    if va is None:
        return None
    if in_sec(ustr, va):
        return read_utf16(va)
    return m.cstr(va)


sec = m.sections["__cfstring"]
rows = []
for i in range(sec["size"] // 32):
    base = sec["addr"] + i * 32
    p = m.ptr_addr(base + 16)
    if not p:
        continue
    s = dec(p)
    if s is None:
        continue
    rows.append((base, p, s))

with open(os.path.join(OUT, "cfstrings.txt"), "w", encoding="utf-8") as f:
    for base, p, s in rows:
        f.write("0x%08x\t0x%08x\t%s\n" % (base, p, s))

print("cfstrings:", len(rows))
zh = [r for r in rows if any("\u4e00" <= ch <= "\u9fff" for ch in r[2])]
print("with chinese:", len(zh))
print("\n===== all CFStrings (chinese first) =====")
for base, p, s in zh:
    print("0x%08x  %s" % (base, s))
print("\n===== ascii CFStrings =====")
for base, p, s in rows:
    if not any("\u4e00" <= ch <= "\u9fff" for ch in s):
        print("0x%08x  %s" % (base, s))
