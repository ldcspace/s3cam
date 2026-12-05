"""Full extraction: UTF-8 aware strings + ObjC class/method dump with IMP addresses."""
import os, re, json, struct, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from machopy import MachO

WORK = r"C:\s3re"
OUT = os.path.join(WORK, "out")
os.makedirs(OUT, exist_ok=True)
m = MachO(os.path.join(WORK, "target.dylib"))
PTRMASK = 0xFFFFFFFFF  # chained-fixup 36-bit vm offset


def ptr(va):
    v = m.u64(va)
    if v is None:
        return None
    if v >> 63:  # bind
        return None
    t = v & PTRMASK
    return t


def objc_str(p):
    if not p:
        return None
    return m.cstr(p)


# ---------- UTF-8 strings ----------
STR_RE = re.compile(rb"[\x20-\x7e\xc2-\xf4\x80-\xbf][\x20-\x7e\xc2-\xf4\x80-\xbf]{2,}")


def utf8_strings(data):
    out = []
    for mo in STR_RE.finditer(data):
        b = mo.group()
        try:
            s = b.decode("utf-8")
        except UnicodeDecodeError:
            continue
        out.append(s)
    return out


sec = m.sections["__cstring"]
raw = m.data[sec["off"]:sec["off"] + sec["size"]]
allstr = utf8_strings(raw)
with open(os.path.join(OUT, "cstring_utf8.txt"), "w", encoding="utf-8") as f:
    f.write("\n".join(allstr))
print("cstring utf8:", len(allstr))
zh = [s for s in allstr if re.search(r"[\u4e00-\u9fff]", s)]
with open(os.path.join(OUT, "cstring_zh.txt"), "w", encoding="utf-8") as f:
    f.write("\n".join(zh))
print("chinese strings:", len(zh))

# ---------- ObjC ----------
classes = []
sec = m.sections["__objc_classlist"]
n = sec["size"] // 8
for i in range(n):
    cp = ptr(sec["addr"] + i * 8)
    if not cp:
        continue
    data = ptr(cp + 32)
    if not data:
        continue
    ro = data
    name = objc_str(ptr(ro + 24))
    sup_ptr = ptr(cp + 8)
    supname = None
    if sup_ptr:
        sdata = ptr(sup_ptr + 32)
        if sdata:
            supname = objc_str(ptr(sdata + 24))
    methods = []
    ml = ptr(ro + 32)
    if ml:
        ef = m.u32(ml)
        cnt = m.u32(ml + 4)
        ent = (ef & 0xFFFC) or 24
        p = ml + 8
        if cnt and cnt < 5000:
            for _ in range(cnt):
                sel = objc_str(ptr(p))
                typ = objc_str(ptr(p + 8))
                imp = ptr(p + 16)
                methods.append({"sel": sel, "types": typ, "imp": imp})
                p += ent
    ivars = []
    ivl = ptr(ro + 40)
    if ivl:
        cnt = m.u32(ivl + 4)
        ent = (m.u32(ivl) & 0xFFFC) or 32
        p = ivl + 8
        if cnt and cnt < 2000:
            for _ in range(cnt):
                # ivar_t { int32 *offset; char *name; char *type; ... }
                nm = objc_str(ptr(p + 8))
                tp = objc_str(ptr(p + 16))
                ivars.append({"name": nm, "type": tp})
                p += ent
    props = []
    pl = ptr(ro + 48)
    classes.append({"name": name, "super": supname, "class_addr": cp, "methods": methods,
                    "ivars": ivars, "nprops": m.u32(pl) if pl else 0})

with open(os.path.join(OUT, "objc_dump.json"), "w", encoding="utf-8") as f:
    json.dump(classes, f, ensure_ascii=False, indent=1)

print("\n== classes ==")
for c in classes:
    print("%-38s : %-24s imeth=%2d ivars=%d" % (c["name"], c["super"], len(c["methods"]), len(c["ivars"])))

print("\n== Chinese strings sample ==")
for s in zh[:80]:
    print("  ", s)
