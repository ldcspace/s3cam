"""ARM64 disassembly with full symbol/stub/selector/cfstring/cstring annotation for the iOS tweak sample."""
import os, sys, struct
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from machopy2 import MachO
import capstone

MASK = 0xFFFFFFFFF
WORK = r"C:\s3re"
PATH = os.path.join(WORK, "target.dylib")


class Ctx:
    def __init__(self, macho):
        self.m = macho
        self.stubs = {}      # stub addr -> import name
        self.selrefs = {}    # selref slot -> selector
        self.classrefs = {}  # classref slot -> class name
        self.cfstrings = {}  # __cfstring obj -> text
        self.symbols = {}
        self._build()

    # ---- helpers ----
    def _sec_contains(self, name, va):
        s = self.m.sections.get(name)
        return s and s["addr"] <= va < s["addr"] + s["size"]

    def read_text(self, va, maxchars=400):
        if va is None:
            return None
        if self._sec_contains("__ustring", va):
            off = self.m.va_to_off(va)
            raw = bytearray()
            for i in range(maxchars):
                ch = self.m.data[off + i * 2: off + i * 2 + 2]
                if len(ch) < 2 or ch == b"\x00\x00":
                    break
                raw += ch
            try:
                return raw.decode("utf-16-le", "replace")
            except Exception:
                return None
        return self.m.cstr(va)

    def _build(self):
        m = self.m
        # symbols
        for s in m.symbols():
            if s["value"]:
                self.symbols.setdefault(s["value"], s["name"])
        # stubs
        sec = m.sections.get("__stubs")
        if sec:
            for i in range(sec["size"] // 12):
                a = sec["addr"] + i * 12
                slot = self._stub_slot(a)
                if slot is None:
                    continue
                r = m.ptr(slot)
                if r and r[0] == "bind" and r[1]:
                    self.stubs[a] = r[1]
        # selrefs / classrefs
        for name, out in (("__objc_selrefs", self.selrefs), ("__objc_classrefs", self.classrefs)):
            sec = m.sections.get(name)
            if not sec:
                continue
            for i in range(sec["size"] // 8):
                slot = sec["addr"] + i * 8
                r = m.ptr(slot)
                if not r:
                    continue
                if name == "__objc_selrefs" and r[0] == "vm":
                    s = m.cstr(r[1])
                    if s:
                        out[slot] = s
                elif name == "__objc_classrefs":
                    if r[0] == "bind":
                        out[slot] = r[1]
                    else:
                        n = m.class_name(r[1])
                        if n:
                            out[slot] = n
        # cfstrings
        sec = m.sections.get("__cfstring")
        if sec:
            for i in range(sec["size"] // 32):
                base = sec["addr"] + i * 32
                p = m.ptr_addr(base + 16)
                if not p:
                    continue
                s = self.read_text(p)
                if s is not None:
                    self.cfstrings[base] = s

    def _stub_slot(self, a):
        code = self.m.read(a, 12)
        if not code:
            return None
        md = capstone.Cs(capstone.CS_ARCH_ARM64, capstone.CS_MODE_ARM)
        md.detail = True
        page = None
        for ins in md.disasm(code, a):
            if ins.mnemonic == "adrp":
                page = ins.operands[1].imm
            elif ins.mnemonic == "ldr" and ins.operands[1].type == capstone.arm64.ARM64_OP_MEM:
                return page + ins.operands[1].mem.disp if page is not None else None
            elif ins.mnemonic == "br":
                break
        return None

    # ---- annotation ----
    def note_for(self, addr):
        parts = []
        if addr in self.selrefs:
            parts.append('sel:"%s"' % self.selrefs[addr])
        if addr in self.classrefs:
            parts.append("class:%s" % self.classrefs[addr])
        if addr in self.cfstrings:
            parts.append('@"%s"' % self.cfstrings[addr].replace("\n", "\\n")[:110])
        if addr in self.stubs:
            parts.append("import:%s" % self.stubs[addr])
        if addr in self.symbols:
            parts.append("sym:%s" % self.symbols[addr])
        if not parts:
            s = self.read_text(addr)
            if s and 2 <= len(s) <= 160 and "\ufffd" not in s:
                parts.append('cstr:"%s"' % s.replace("\n", "\\n"))
        return " ".join(parts)

    def note_for_slot(self, slot):
        if slot in self.selrefs:
            return 'slot sel:"%s"' % self.selrefs[slot]
        if slot in self.classrefs:
            return "slot class:%s" % self.classrefs[slot]
        return ""


def disasm(ctx, start, max_ins=600, stop_at_ret=True):
    m = ctx.m
    md = capstone.Cs(capstone.CS_ARCH_ARM64, capstone.CS_MODE_ARM)
    md.detail = True
    off = m.va_to_off(start)
    code = m.data[off:off + max_ins * 4]
    regs = {}
    out = []
    for ins in md.disasm(code, start):
        note = ""
        mn, ops = ins.mnemonic, ins.op_str
        if mn == "adrp" and len(ins.operands) == 2:
            try:
                regs[ins.operands[0].reg] = ins.operands[1].imm
            except Exception:
                pass
        elif mn in ("add", "ldr", "str") and ins.operands:
            try:
                if mn == "add" and len(ins.operands) == 3 and ins.operands[1].type == capstone.arm64.ARM64_OP_REG:
                    base = regs.get(ins.operands[1].reg)
                    if base is not None:
                        a = base + ins.operands[2].imm
                        regs[ins.operands[0].reg] = a
                        note = ctx.note_for(a)
                elif mn in ("ldr", "str") and ins.operands[1].type == capstone.arm64.ARM64_OP_MEM:
                    mem = ins.operands[1].mem
                    base = regs.get(mem.base)
                    if base is not None:
                        a = base + mem.disp
                        if mn == "ldr":
                            r = m.ptr(a)
                            if r and r[0] == "vm":
                                regs[ins.operands[0].reg] = r[1]
                                note = ctx.note_for(r[1])
                            elif r and r[0] == "bind":
                                note = "import:%s" % r[1]
                            note = note or ctx.note_for_slot(a)
                        else:
                            note = ctx.note_for_slot(a)
            except Exception:
                pass
        elif mn in ("bl", "b") and ins.operands and ins.operands[0].type == capstone.arm64.ARM64_OP_IMM:
            tgt = ins.operands[0].imm
            if tgt in ctx.stubs:
                note = "-> %s" % ctx.stubs[tgt]
            elif tgt in ctx.symbols:
                note = "-> %s" % ctx.symbols[tgt]
            else:
                note = "-> sub_%x" % tgt
        out.append((ins.address, ins.bytes.hex(), "%s %s" % (mn, ops), note))
        if stop_at_ret and mn == "ret" and len(out) > 3:
            break
        if len(out) >= max_ins:
            break
    return out


def dump(start, max_ins=600, path=PATH):
    m = MachO(path)
    ctx = Ctx(m)
    for a, b, t, note in disasm(ctx, start, max_ins):
        print("0x%08x  %-10s %-44s %s" % (a, b, t, note))


if __name__ == "__main__":
    dump(int(sys.argv[1], 16), int(sys.argv[2]) if len(sys.argv) > 2 else 600)
