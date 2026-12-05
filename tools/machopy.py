"""Minimal, dependency-light Mach-O (64-bit) parser: symbol table, ObjC class dump, sections."""
import os, struct, json

MASK = 0xFFFFFFFF


class MachO:
    def __init__(self, path):
        self.path = path
        with open(path, "rb") as f:
            self.data = f.read()
        self.base = 0x100000000  # default arm64
        magic = struct.unpack_from("<I", self.data, 0)[0]
        assert magic == 0xFEEDFACF, hex(magic)
        (self.magic, self.cputype, self.cpusub, self.filetype,
         self.ncmds, self.sizeofcmds, self.flags) = struct.unpack_from("<IiiIIII", self.data, 0)
        self.segments = []   # (name, vmaddr, vmsize, fileoff, filesize)
        self.sections = {}   # name -> dict(seg, addr, size, off)
        self.symtab = None
        self.dysymtab = None
        self.exports = []    # (name, addr)
        self._parse_load_commands()

    # ---------- load commands ----------
    def _parse_load_commands(self):
        off = 32
        for _ in range(self.ncmds):
            cmd, cmdsize = struct.unpack_from("<II", self.data, off)
            if cmd == 0x19:  # LC_SEGMENT_64
                segname = self.data[off + 8:off + 24].rstrip(b"\x00").decode("ascii", "replace")
                vmaddr, vmsize, fileoff, filesize = struct.unpack_from("<QQQQ", self.data, off + 24)
                nsects = struct.unpack_from("<I", self.data, off + 64)[0]
                self.segments.append((segname, vmaddr, vmsize, fileoff, filesize))
                if segname == "__TEXT":
                    self.base = vmaddr
                soff = off + 72
                for _s in range(nsects):
                    sectname = self.data[soff:soff + 16].rstrip(b"\x00").decode("ascii", "replace")
                    segn = self.data[soff + 16:soff + 32].rstrip(b"\x00").decode("ascii", "replace")
                    addr, size, offset = struct.unpack_from("<QQI", self.data, soff + 32)
                    self.sections[sectname] = {"seg": segn, "addr": addr, "size": size, "off": offset}
                    soff += 80
            elif cmd == 0x2:  # LC_SYMTAB
                symoff, nsyms, stroff, strsize = struct.unpack_from("<IIII", self.data, off + 8)
                self.symtab = (symoff, nsyms, stroff, strsize)
            elif cmd == 0x80000034:  # LC_DYLD_EXPORTS_TRIE
                eoff, esize = struct.unpack_from("<II", self.data, off + 8)
                self._parse_exports(eoff, esize)
            elif cmd == 0xB:  # LC_DYSYMTAB
                self.dysymtab = struct.unpack_from("<18I", self.data, off + 8)
            off += cmdsize

    # ---------- exports trie ----------
    def _parse_exports(self, start, size):
        blob = self.data[start:start + size]

        def walk(node_off, prefix, depth=0):
            if node_off >= len(blob) or depth > 64:
                return
            try:
                terminal_size = blob[node_off]
            except IndexError:
                return
            p = node_off + 1
            if terminal_size:
                flags = blob[p]
                p += 1
                if flags & 0x08:  # re-export
                    pass
                else:
                    addr_val = 0
                    shift = 0
                    while True:
                        b = blob[p]
                        p += 1
                        addr_val |= (b & 0x7F) << shift
                        shift += 7
                        if not (b & 0x80):
                            break
                    self.exports.append((prefix, addr_val))
            nchild = blob[p]
            p += 1
            for _ in range(nchild):
                end = blob.index(b"\x00", p)
                label = blob[p:end].decode("ascii", "replace")
                p = end + 1
                child_off = 0
                shift = 0
                while True:
                    b = blob[p]
                    p += 1
                    child_off |= (b & 0x7F) << shift
                    shift += 7
                    if not (b & 0x80):
                        break
                walk(child_off, prefix + label, depth + 1)

        walk(0, "")

    # ---------- symbols ----------
    def symbols(self):
        out = []
        symoff, nsyms, stroff, strsize = self.symtab
        stro = self.data[stroff:stroff + strsize]
        for i in range(nsyms):
            strx, ntype, nsect, ndesc, nvalue = struct.unpack_from("<IBBHQ", self.data, symoff + i * 16)
            end = stro.find(b"\x00", strx)
            name = stro[strx:end].decode("utf-8", "replace")
            out.append({"name": name, "type": ntype, "sect": nsect, "desc": ndesc, "value": nvalue})
        return out

    # ---------- helpers ----------
    def va_to_off(self, va):
        for segname, vmaddr, vmsize, fileoff, filesize in self.segments:
            if not filesize:
                continue
            if vmaddr <= va < vmaddr + filesize:
                return fileoff + (va - vmaddr)
        return None

    def read(self, va, n):
        off = self.va_to_off(va)
        if off is None or off + n > len(self.data):
            return None
        return self.data[off:off + n]

    def u64(self, va):
        b = self.read(va, 8)
        return None if b is None else struct.unpack("<Q", b)[0]

    def u32(self, va):
        b = self.read(va, 4)
        return None if b is None else struct.unpack("<I", b)[0]

    def i32(self, va):
        b = self.read(va, 4)
        return None if b is None else struct.unpack("<i", b)[0]

    def cstr(self, va, maxlen=4096):
        off = self.va_to_off(va)
        if off is None:
            return None
        end = self.data.find(b"\x00", off)
        if end < 0 or end - off > maxlen:
            return None
        return self.data[off:end].decode("utf-8", "replace")

    # ---------- objc ----------
    def objc_classes(self):
        sec = self.sections.get("__objc_classlist")
        if not sec:
            return []
        n = sec["size"] // 8
        out = []
        for i in range(n):
            p = self.u64(sec["addr"] + i * 8)
            if not p:
                continue
            c = self._class_at(p)
            if c:
                out.append(c)
        return out

    def _class_at(self, p):
        isa = self.u64(p)
        sup = self.u64(p + 8)
        data = self.u64(p + 32)
        if not data:
            return None
        # class_t on-disk: data may have low bits set (flags)
        ro = data & ~0x7
        name_ptr = self.u64(ro + 24)
        name = self.cstr(name_ptr) if name_ptr else None
        sup_name = None
        if sup:
            sdata = self.u64(sup + 32)
            if sdata:
                sro = sdata & ~0x7
                sp = self.u64(sro + 24)
                sup_name = self.cstr(sp) if sp else None
        methods = self._methods(self.u64(ro + 32))
        return {"name": name, "super": sup_name, "addr": p, "methods": methods}

    def _methods(self, ml):
        out = []
        if not ml:
            return out
        entsize_flags = self.u32(ml)
        if entsize_flags is None:
            return out
        count = self.u32(ml + 4)
        if not count or count > 4000:
            return out
        entsize = entsize_flags & 0xFFFC or 24
        p = ml + 8
        for _ in range(count):
            name_ptr = self.u64(p)
            types_ptr = self.u64(p + 8)
            imp = self.u64(p + 16)
            sel = self.cstr(name_ptr) if name_ptr else None
            types = self.cstr(types_ptr) if types_ptr else None
            out.append({"sel": sel, "types": types, "imp": imp})
            p += entsize
        return out


if __name__ == "__main__":
    m = MachO(r"C:\s3re\target.dylib")
    print("base:", hex(m.base), "sections:", len(m.sections), "segments:", len(m.segments))
    print("symtab:", m.symtab, "exports:", len(m.exports))
    syms = m.symbols()
    print("symbols:", len(syms))
    print("first 10 exports:", m.exports[:10])
    classes = m.objc_classes()
    print("objc classes:", len(classes))
    for c in classes[:200]:
        print("  %-40s : %s  (%d methods)" % (c["name"], c["super"], len(c["methods"])))
