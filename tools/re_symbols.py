"""Dump symbol table + ObjC class/method map for the sample."""
import os, json
import lief

WORK = r"C:\s3re"
OUT = os.path.join(WORK, "out")
os.makedirs(OUT, exist_ok=True)
binary = lief.parse(os.path.join(WORK, "target.dylib"))

# ---------- symbols ----------
rows = []
for sym in binary.symbols:
    try:
        rows.append((sym.name, sym.value, str(sym.type).split(".")[-1], str(sym.binding).split(".")[-1]))
    except Exception:
        pass
with open(os.path.join(OUT, "symbols.txt"), "w", encoding="utf-8") as f:
    for name, val, typ, bind in rows:
        f.write("%016x\t%s\t%s\t%s\n" % (val, typ, bind, name))
print("symbols dumped:", len(rows))

# ---------- objc ----------
def cstr_at(buf, base, addr):
    off = addr - base
    if off < 0 or off >= len(buf):
        return None
    end = buf.find(b"\x00", off)
    return buf[off:end].decode("utf-8", "replace")

sections = {s.name: s for s in binary.sections}
imgbase = min(s.virtual_address for s in binary.sections)

def content(name):
    s = sections.get(name)
    return (s.virtual_address, bytes(s.content)) if s else (0, b"")

cn_base, cn_buf = content("__objc_classname")
mn_base, mn_buf = content("__objc_methname")
mt_base, mt_buf = content("__objc_methtype")

meta = binary.objc_metadata
print("objc_metadata:", meta is not None)
dump = []
if meta is not None:
    for cls in meta.classes:
        methods = []
        for m in cls.methods:
            methods.append((m.name, hex(m.address) if m.address else None, str(m.kind) if hasattr(m, "kind") else ""))
        dump.append({"name": cls.name, "super": getattr(cls, "super_class", None) and cls.super_class.name,
                     "methods": methods})
    with open(os.path.join(OUT, "objc_classes.json"), "w", encoding="utf-8") as f:
        json.dump(dump, f, ensure_ascii=False, indent=1)
    print("objc classes:", len(dump))
