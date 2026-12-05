"""Mach-O 64 readers with dyld-chained-fixups + relative method lists (iOS 14+ ABI)."""
import os, struct


MASK = 0xFFFFFFFFF


class MachO:
    def __init__(self, path):
        self.path = path
        with open(path, "rb") as f:
            self.data = f.read()
        magic = struct.unpack_from("<I", self.data, 0)[0]
        assert magic == 0xFEEDFACF, hex(magic)
        (self.magic, self.cputype, self.cpusub, self.filetype,
         self.ncmds, self.sizeofcmds, self.flags) = struct.unpack_from("<IiiIIII", self.data, 0)
        self.segments = []
        self.sections = {}
        self.symtab = None
        self.chained = None       # (imports_offset, symbols_offset, imports_count, imports_format)
        self.symbols_cache = None
        self._parse_lc()
        self._parse_imports()

    # ---------------- load commands ----------------
    def _parse_lc(self):
        off = 32
        for _ in range(self.ncmds):
            cmd, cmdsize = struct.unpack_from("<II", self.data, off)
            if cmd == 0x19:  # LC_SEGMENT_64
                segname = self.data[off + 8:off + 24].rstrip(b"\x00").decode("ascii", "replace")
                vmaddr, vmsize, fileoff, filesize = struct.unpack_from("<QQQQ", self.data, off + 24)
                self.segments.append((segname, vmaddr, vmsize, fileoff, filesize))
                nsects = struct.unpack_from("<I", self.data, off + 64)[0]
                soff = off + 72
                for _s in range(nsects):
                    sectname = self.data[soff:soff + 16].rstrip(b"\x00").decode("ascii", "replace")
                    segn = self.data[soff + 16:soff + 32].rstrip(b"\x00").decode("ascii", "replace")
                    addr, size, offset = struct.unpack_from("<QQI", self.data, soff + 32)
                    self.sections[sectname] = {"seg": segn, "addr": addr, "size": size, "off": offset}
                    soff += 80
            elif cmd == 0x2:  # LC_SYMTAB
                self.symtab = struct.unpack_from("<IIII", self.data, off + 8)
            elif cmd == 0x80000033:  # LC_DYLD_CHAINED_FIXUPS
                foff, fsize = struct.unpack_from("<II", self.data, off + 8)
                (ver, starts_off, imports_off, symbols_off, imports_count,
                 imports_format, symbols_format) = struct.unpack_from("<7I", self.data, foff)
                self.chained = {"fileoff": foff, "imports_off": foff + imports_off,
                                "symbols_off": foff + symbols_off, "count": imports_count,
                                "format": imports_format}
            off += cmdsize

    def _parse_imports(self):
        self.imports = []
        if not self.chained:
            self.imports_ok = False
            return
        c = self.chained
        if c["format"] not in (1, 2, 3) or c["count"] > 100000:
            repaired = self._repair_chained_header()
            if repaired:
                self.chained = repaired
                c = repaired
        if c["format"] not in (1, 2, 3) or c["count"] > 100000:
            self.imports_ok = False
            return
        self.imports_ok = True
        for i in range(c["count"]):
            if c["format"] == 1:  # DYLD_CHAINED_IMPORT
                raw = struct.unpack_from("<I", self.data, c["imports_off"] + i * 4)[0]
                lib_ord = raw & 0xFF
                weak = (raw >> 8) & 1
                name_off = raw >> 9
            elif c["format"] == 2:  # ADDEND
                raw = struct.unpack_from("<Q", self.data, c["imports_off"] + i * 8)[0]
                lib_ord = raw & 0xFF
                weak = (raw >> 8) & 1
                name_off = (raw >> 9) & 0x7FFFFF
            elif c["format"] == 3:  # ADDEND64
                raw = struct.unpack_from("<Q", self.data, c["imports_off"] + i * 16)[0]
                lib_ord = raw & 0xFFFF
                weak = (raw >> 16) & 1
                name_off = (raw >> 32) & 0xFFFFFFFF
            else:
                name_off = 0
                lib_ord = 0
            p = c["symbols_off"] + name_off
            end = self.data.find(b"\x00", p)
            self.imports.append({"name": self.data[p:end].decode("utf-8", "replace"),
                                 "lib": lib_ord, "weak": bool(weak)})

    def _repair_chained_header(self):
        """Some dump tools rewrite __LINKEDIT and leave LC_DYLD_CHAINED_FIXUPS pointing at a stale offset.
        Scan segment file regions for a structurally valid dyld_chained_fixups_header instead."""
        for segname, vmaddr, vmsize, fileoff, filesize in self.segments:
            if not filesize:
                continue
            start = fileoff
            end = min(fileoff + min(filesize, 0x20000), len(self.data)) - 28
            off = start
            while off < end:
                v = struct.unpack_from("<7I", self.data, off)
                if (v[0] == 0 and 0x10 <= v[1] <= 0x400 and v[2] < v[3] < 0x200000
                        and 0 < v[4] <= 200000 and v[5] in (1, 2, 3) and v[6] in (0, 1)):
                    # sanity: first import name should look like a symbol
                    name_off = v[3]
                    p = off + name_off
                    while p < len(self.data) and self.data[p] == 0:
                        p += 1
                    if p < len(self.data) and self.data[p:p + 1] in (b"_", b"$", b"o", b"O", b"W", b"F", b"S", b"P"):
                        return {"fileoff": off, "imports_off": off + v[2],
                                "symbols_off": off + v[3], "count": v[4], "format": v[5]}
                off += 4
        return None

    # ---------------- memory helpers ----------------
    def va_to_off(self, va):
        for segname, vmaddr, vmsize, fileoff, filesize in self.segments:
            if filesize and vmaddr <= va < vmaddr + filesize:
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

    def u16(self, va):
        b = self.read(va, 2)
        return None if b is None else struct.unpack("<H", b)[0]

    def cstr(self, va, maxlen=8192):
        off = self.va_to_off(va)
        if off is None:
            return None
        end = self.data.find(b"\x00", off)
        if end < 0 or end - off > maxlen:
            return None
        try:
            return self.data[off:end].decode("utf-8")
        except UnicodeDecodeError:
            return self.data[off:end].decode("utf-8", "replace")

    def ptr(self, va):
        """Resolve a chained-fixup pointer. Returns ('vm', addr) / ('bind', name) / None."""
        v = self.u64(va)
        if v is None or v == 0:
            return None
        if v >> 63:
            ordinal = v & 0xFFFFFF
            if ordinal < len(self.imports):
                return ("bind", self.imports[ordinal]["name"])
            return ("bind", None)
        return ("vm", v & MASK)

    def ptr_addr(self, va):
        r = self.ptr(va)
        return r[1] if r and r[0] == "vm" else None

    def ptr_str(self, va):
        a = self.ptr_addr(va)
        return self.cstr(a) if a else None

    # ---------------- symbols ----------------
    def symbols(self):
        if self.symbols_cache is not None:
            return self.symbols_cache
        out = []
        symoff, nsyms, stroff, strsize = self.symtab
        stro = self.data[stroff:stroff + strsize]
        for i in range(nsyms):
            strx, ntype, nsect, ndesc, nvalue = struct.unpack_from("<IBBHQ", self.data, symoff + i * 16)
            end = stro.find(b"\x00", strx)
            out.append({"name": stro[strx:end].decode("utf-8", "replace"), "type": ntype,
                        "sect": nsect, "desc": ndesc, "value": nvalue})
        self.symbols_cache = out
        return out

    def symbol_map(self):
        d = {}
        for s in self.symbols():
            d.setdefault(s["value"], []).append(s["name"])
        return d

    # ---------------- objc ----------------
    def method_list(self, ml):
        """Parse absolute or relative method list; returns [{sel,types,imp}]."""
        out = []
        if not ml:
            return out
        ef = self.u32(ml)
        cnt = self.u32(ml + 4)
        if ef is None or not cnt or cnt > 8000:
            return out
        relative = bool(ef & 0x80000000)
        ent = ef & 0x7FFFFFFF
        ent = ent & 0xFFFC if not relative else 12
        if not ent:
            ent = 12 if relative else 24
        p = ml + 8
        for _ in range(cnt):
            if relative:
                sel_off = self.i32(p)
                typ_off = self.i32(p + 4)
                imp_off = self.i32(p + 8)
                sel = None
                if sel_off is not None:
                    slot = p + sel_off
                    # relative method lists point at a SEL slot (or, rarely, at the literal string)
                    target = self.ptr_addr(slot)
                    sel = self.cstr(target) if target else None
                    if sel is None:
                        sel = self.cstr(slot)
                types = None
                if typ_off is not None:
                    types = self.cstr(p + 4 + typ_off)
                imp = (p + 8 + (imp_off & ~3)) if imp_off is not None and imp_off else None
            else:
                sel = self.ptr_str(p)
                types = self.ptr_str(p + 8)
                imp = self.ptr_addr(p + 16)
            out.append({"sel": sel, "types": types, "imp": imp})
            p += ent
        return out

    def _ro_of(self, cls):
        data_ptr = self.ptr_addr(cls + 32)
        return data_ptr

    def class_name(self, cls):
        if not cls:
            return None
        ro = self._ro_of(cls)
        if not ro:
            return None
        return self.ptr_str(ro + 24)

    def class_info(self, cls):
        ro = self._ro_of(cls)
        if not ro:
            return None
        name = self.ptr_str(ro + 24)
        sup_raw = self.ptr(cls + 8)
        sup = None
        if sup_raw:
            sup = self.class_name(sup_raw[1]) if sup_raw[0] == "vm" else sup_raw[1]
        imeth = self.method_list(self.ptr_addr(ro + 32))
        # metaclass (class methods)
        isa_raw = self.ptr(cls)
        cmeth = []
        if isa_raw and isa_raw[0] == "vm":
            mro = self._ro_of(isa_raw[1])
            if mro:
                cmeth = self.method_list(self.ptr_addr(mro + 32))
        # ivars
        ivars = []
        ivl = self.ptr_addr(ro + 48)
        if ivl:
            cnt = self.u32(ivl + 4)
            p = ivl + 8
            if cnt and cnt < 3000:
                for _ in range(cnt):
                    ivars.append({"name": self.ptr_str(p + 8), "type": self.ptr_str(p + 16)})
                    p += 32
        # properties
        props = []
        pl = self.ptr_addr(ro + 64)
        if pl:
            cnt = self.u32(pl + 4)
            p = pl + 8
            if cnt and cnt < 3000:
                for _ in range(cnt):
                    props.append(self.ptr_str(p))
                    p += 16
        return {"name": name, "super": sup, "addr": cls, "imeth": imeth, "cmeth": cmeth,
                "ivars": ivars, "props": props}

    def objc_classes(self):
        sec = self.sections.get("__objc_classlist")
        out = []
        if not sec:
            return out
        for i in range(sec["size"] // 8):
            cp = self.ptr_addr(sec["addr"] + i * 8)
            if cp:
                info = self.class_info(cp)
                if info and info["name"]:
                    out.append(info)
        return out

    def objc_categories(self):
        sec = self.sections.get("__objc_catlist")
        out = []
        if not sec:
            return out
        for i in range(sec["size"] // 8):
            cp = self.ptr_addr(sec["addr"] + i * 8)
            if not cp:
                continue
            cat = {"name": self.ptr_str(cp)}
            cls = self.ptr(cp + 8)
            if cls:
                cat["class"] = self.class_name(cls[1]) if cls[0] == "vm" else cls[1]
            cat["imeth"] = self.method_list(self.ptr_addr(cp + 16))
            cat["cmeth"] = self.method_list(self.ptr_addr(cp + 24))
            out.append(cat)
        return out

    def init_functions(self):
        sec = self.sections.get("__init_offsets") or self.sections.get("__mod_init_func")
        out = []
        if not sec:
            return out
        if "init_offsets" in sec["name"] if "name" in sec else False:
            pass
        for i in range(sec["size"] // 4):
            raw = self.i32(sec["addr"] + i * 4)
            if raw is None:
                continue
            out.append(sec["addr"] + i * 4 + raw)
        return out
