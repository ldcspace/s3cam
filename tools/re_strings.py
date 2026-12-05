"""Extract strings + ObjC metadata from the staged sample."""
import os, re, json, sys
import lief

WORK = r"C:\s3re"
OUT = os.path.join(WORK, "out")
os.makedirs(OUT, exist_ok=True)
PATH = os.path.join(WORK, "target.dylib")

binary = lief.parse(PATH)


def section(name):
    for s in binary.sections:
        if s.name == name:
            return s
    return None


def cstr_strings(data, minlen=3):
    out = []
    cur = bytearray()
    for byte in data:
        if 32 <= byte < 127:
            cur.append(byte)
        else:
            if len(cur) >= minlen:
                out.append(cur.decode("ascii", "replace"))
            cur = bytearray()
    if len(cur) >= minlen:
        out.append(cur.decode("ascii", "replace"))
    return out


def utf16_strings(data, minlen=2):
    out = []
    cur = []
    for i in range(0, len(data) - 1, 2):
        v = data[i] | (data[i + 1] << 8)
        if 32 <= v < 0xD800 or 0x4E00 <= v <= 0x9FFF or 0x3000 <= v <= 0x303F or 0xFF00 <= v <= 0xFF65:
            cur.append(chr(v))
        else:
            if len(cur) >= minlen:
                out.append("".join(cur))
            cur = []
    if len(cur) >= minlen:
        out.append("".join(cur))
    return out


sec_cstr = section("__cstring")
sec_ustr = section("__ustring")
sec_meth = section("__objc_methname")
sec_cls = section("__objc_classname")

raw_c = bytes(sec_cstr.content) if sec_cstr else b""
raw_u = bytes(sec_ustr.content) if sec_ustr else b""
raw_m = bytes(sec_meth.content) if sec_meth else b""
raw_cls = bytes(sec_cls.content) if sec_cls else b""

cstrings = cstr_strings(raw_c)
methnames = cstr_strings(raw_m)
classnames = cstr_strings(raw_cls, 2)
ustrings = utf16_strings(raw_u, 2)

with open(os.path.join(OUT, "cstrings.txt"), "w", encoding="utf-8") as f:
    f.write("\n".join(cstrings))
with open(os.path.join(OUT, "objc_methnames.txt"), "w", encoding="utf-8") as f:
    f.write("\n".join(methnames))
with open(os.path.join(OUT, "objc_classnames.txt"), "w", encoding="utf-8") as f:
    f.write("\n".join(classnames))
with open(os.path.join(OUT, "ustrings.txt"), "w", encoding="utf-8") as f:
    f.write("\n".join(ustrings))

print("cstrings:", len(cstrings), "methnames:", len(methnames), "classnames:", len(classnames), "ustrings:", len(ustrings))
print("\n-- ObjC classes --")
for c in classnames:
    print("   ", c)
