"""Dump ObjC categories (tweak hook containers) + all methods with IMPs."""
import os, sys, json
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from machopy import MachO

WORK = r"C:\s3re"
OUT = os.path.join(WORK, "out")
m = MachO(os.path.join(WORK, "target.dylib"))
MASK = 0xFFFFFFFFF


def ptr(va):
    v = m.u64(va)
    if v is None or v >> 63:
        return None
    return v & MASK


def s(p):
    return m.cstr(p) if p else None


def method_list(ml):
    out = []
    if not ml:
        return out
    ef = m.u32(ml)
    cnt = m.u32(ml + 4)
    if ef is None or not cnt or cnt > 5000:
        return out
    ent = (ef & 0xFFFC) or 24
    p = ml + 8
    for _ in range(cnt):
        out.append({"sel": s(ptr(p)), "types": s(ptr(p + 8)), "imp": ptr(p + 16)})
        p += ent
    return out


# ---- categories ----
sec = m.sections["__objc_catlist"]
cats = []
for i in range(sec["size"] // 8):
    cp = ptr(sec["addr"] + i * 8)
    if not cp:
        continue
    name = s(ptr(cp))
    clsref = ptr(cp + 8)
    im = method_list(ptr(cp + 16))
    cm = method_list(ptr(cp + 24))
    target = None
    if clsref:
        cdata = ptr(clsref + 32)
        if cdata:
            target = s(ptr(cdata + 24))
    cats.append({"category": name, "on_class": target, "instance": im, "class": cm})
print("== categories (%d) ==" % len(cats))
for c in cats:
    print("\n[%s on %s]  imeth=%d cmeth=%d" % (c["category"], c["on_class"], len(c["instance"]), len(c["class"])))
    for meth in c["instance"]:
        print("   - %-70s imp=0x%x" % (meth["sel"], meth["imp"] or 0))
    for meth in c["class"]:
        print("   + %-70s imp=0x%x" % (meth["sel"], meth["imp"] or 0))

with open(os.path.join(OUT, "objc_categories.json"), "w", encoding="utf-8") as f:
    json.dump(cats, f, ensure_ascii=False, indent=1)
