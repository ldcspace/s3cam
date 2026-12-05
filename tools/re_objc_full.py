"""Full ObjC dump: classes, categories, init functions, using the iOS14+ ABI reader."""
import os, sys, json
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from machopy2 import MachO

WORK = r"C:\s3re"
OUT = os.path.join(WORK, "out")
os.makedirs(OUT, exist_ok=True)
m = MachO(os.path.join(WORK, "target.dylib"))

print("imports:", len(m.imports), "chained format:", m.chained and m.chained["format"])
print("init functions:", [hex(x) for x in m.init_functions()])

classes = m.objc_classes()
cats = m.objc_categories()

with open(os.path.join(OUT, "objc_full.json"), "w", encoding="utf-8") as f:
    json.dump({"classes": classes, "categories": cats}, f, ensure_ascii=False, indent=1)

print("\n===== CLASSES (%d) =====" % len(classes))
for c in classes:
    print("%-42s : %-30s im=%3d cm=%3d props=%d ivars=%d" % (
        c["name"], c["super"], len(c["imeth"]), len(c["cmeth"]), len(c["props"]), len(c["ivars"])))

print("\n===== CATEGORIES (%d) =====" % len(cats))
for c in cats:
    print("\n[%s on %s] im=%d cm=%d" % (c["name"], c.get("class"), len(c["imeth"]), len(c["cmeth"])))
    for meth in c["imeth"]:
        print("   - %-64s imp=0x%x" % (meth["sel"], meth["imp"] or 0))
    for meth in c["cmeth"]:
        print("   + %-64s imp=0x%x" % (meth["sel"], meth["imp"] or 0))
