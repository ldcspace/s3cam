"""Stage the non-ASCII-named sample to an ASCII path, then parse it."""
import os, shutil, hashlib, lief

ROOT = r"D:\Vscode\S三色相机"
WORK = r"C:\s3re"
os.makedirs(WORK, exist_ok=True)


def stage():
    src = None
    for name in os.listdir(ROOT):
        if name.lower().endswith(".dylib"):
            src = os.path.join(ROOT, name)
            original = name
            break
    if not src:
        raise SystemExit("no dylib")
    dst = os.path.join(WORK, "target.dylib")
    if (not os.path.exists(dst)) or os.path.getsize(dst) != os.path.getsize(src):
        shutil.copy2(src, dst)
    h = hashlib.sha256(open(dst, "rb").read()).hexdigest()
    print("original name:", original.encode("utf-8"))
    print("staged:", dst)
    print("size:", os.path.getsize(dst), "sha256:", h)
    return dst


def dump(path):
    binary = lief.parse(path)
    if binary is None:
        print("lief: None")
        return
    print("cpu:", binary.header.cpu_type, "ftype:", binary.header.file_type, "flags:", hex(binary.header.flags_list.__len__() and 0))
    print("\n-- load commands / dylibs (%d) --" % len(binary.libraries))
    for lib in binary.libraries:
        print("   ", lib.name)
    print("\n-- sections --")
    for s in binary.sections:
        print("   %-16s %-16s addr=0x%09x size=0x%08x off=0x%08x" % (
            s.segment_name, s.name, s.virtual_address, s.size, s.offset))
    print("\nexports:", len(binary.exported_functions), "imports:", len(binary.imported_functions),
          "symbols:", len(binary.symbols))
    if binary.has_encryption_info:
        ei = binary.encryption_info
        print("ENCRYPTED cryptid=%d off=0x%x size=0x%x" % (ei.crypt_id, ei.crypt_offset, ei.crypt_size))
    else:
        print("no LC_ENCRYPTION_INFO -> decrypted")
    objc = binary.has_objc_metadata
    print("has objc metadata:", objc)


if __name__ == "__main__":
    p = stage()
    dump(p)
