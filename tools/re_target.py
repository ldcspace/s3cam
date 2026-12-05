"""Locate + parse the target dylib regardless of non-ASCII filename encoding."""
import os, sys, glob
import lief

ROOT = r"D:\Vscode\S三色相机"

def find_target():
    for name in os.listdir(ROOT):
        if name.lower().endswith(".dylib"):
            return os.path.join(ROOT, name)
    raise SystemExit("no dylib found")

def dump(path):
    print("target:", path)
    print("size:", os.path.getsize(path))
    with open(path, "rb") as f:
        hdr = f.read(64)
    print("magic:", hdr[:4].hex(), "cputype:", int.from_bytes(hdr[4:8], "little"),
          "subtype:", int.from_bytes(hdr[8:12], "little"),
          "filetype:", int.from_bytes(hdr[12:16], "little"),
          "ncmds:", int.from_bytes(hdr[16:20], "little"),
          "sizeofcmds:", int.from_bytes(hdr[20:24], "little"),
          "flags:", hex(int.from_bytes(hdr[24:28], "little")))

    binary = lief.parse(path)
    if binary is None:
        print("lief returned None")
        return None
    print("cpu:", binary.header.cpu_type, "filetype:", binary.header.file_type)
    print("libraries:", len(binary.libraries))
    for lib in binary.libraries:
        print("   ", lib.name)
    print("sections:")
    for s in binary.sections:
        print("   %-20s %-16s addr=0x%09x size=0x%08x off=0x%08x" % (s.segment_name, s.name, s.virtual_address, s.size, s.offset))
    print("exported symbols:", len(binary.exported_functions))
    print("imported symbols:", len(binary.imported_functions))
    print("symbols:", len(binary.symbols))
    if binary.has_encryption_info:
        ei = binary.encryption_info
        print("ENCRYPTED cryptid=%d off=0x%x size=0x%x" % (ei.crypt_id, ei.crypt_offset, ei.crypt_size))
    else:
        print("no LC_ENCRYPTION_INFO -> already decrypted")
    return binary

if __name__ == "__main__":
    dump(find_target())
