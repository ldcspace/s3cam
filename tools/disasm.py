"""ARM64 disassembly helpers on top of machopy: annotate adrp/ldr (selref, cfstring, classref, cstring)."""
import os, sys, struct
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from machopy2 import MachO
import capstone

MASK = 0xFFFFFFFFF
WORK = r"C:\s3re"


class Resolver:
    def __init__(self, macho):
        self.m = macho
        self.selrefs = {}
        self.classrefs = {}
        self.cfstrings = {}
        self.cstrings = {}
        self.symbols = {}
        self._build()

    def _build(self):
        m = self.m
        sec = m.sections.get("__objc_selrefs")
        if sec:
            for i in range(sec["size"] // 8):
                a = sec["addr"] + i * 8
                t = m.ptr_addr(a)
                if t:
                    s = m.cstr(t)
                    if s:
                        self.selrefs[a] = s
        sec = m.sections.get("__objc_classrefs")
        if sec:
            for i in range(sec["size"] // 8):
                a = sec["addr"] + i * 8
                r = m.ptr(a)
                if not r:
                    continue
                if r[0] == "bind":
                    self.classrefs[a] = r[1]
                else:
                    n = m.class_name(r[1])
                    if n:
                        self.classrefs[a] = n
        sec = m.sections.get("__cfstring")
        if sec:
            for i in range(sec["size"] // 32):
                base = sec["addr"] + i * 32
                p = m.ptr_addr(base + 16)
                if p:
                    s = m.cstr(p)
                    if s is not None:
                        self.cfstrings[base] = s
        for s in m.symbols():
            if s["value"]:
                self.symbols.setdefault(s["value"], s["name"])

    def near_symbol(self, addr):
        return self.symbols.get(addr)


def annotate(res, macho, start, max_ins=400, stop_at_ret=True):
    """Linear disassembly with adrp/add/ldr annotation. Returns list of (addr, bytes_hex, text, note)."""
    md = capstone.Cs(capstone.CS_ARCH_ARM64, capstone.CS_MODE_ARM)
    md.detail = True
    code = macho.data[macho.va_to_off(start):macho.va_to_off(start) + max_ins * 4]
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
            # resolve [reg, #imm] or reg, reg, #imm
            try:
                if mn == "add" and len(ins.operands) == 3 and ins.operands[1].type == capstone.arm64.ARM64_OP_REG:
                    base = regs.get(ins.operands[1].reg)
                    if base is not None:
                        addr = base + ins.operands[2].imm
                        regs[ins.operands[0].reg] = addr
                        note = res.note_for(addr, macho)
                elif mn in ("ldr", "str") and len(ins.operands) >= 2 and ins.operands[1].type == capstone.arm64.ARM64_OP_MEM:
                    mem = ins.operands[1].mem
                    base = regs.get(mem.base)
                    if base is not None:
                        addr = base + mem.disp
                        if mn == "ldr":
                            v = macho.u64(addr)
                            if v:
                                tgt = v & MASK if not (v >> 63) else None
                                if tgt:
                                    regs[ins.operands[0].reg] = tgt
                                    note = res.note_for(tgt, macho)
                                note = note or res.note_for_slot(addr)
                        else:
                            note = res.note_for_slot(addr)
            except Exception:
                pass
        elif mn in ("bl", "b") and ins.operands and ins.operands[0].type == capstone.arm64.ARM64_OP_IMM:
            tgt = ins.operands[0].imm
            nm = res.near_symbol(tgt)
            note = "-> %s" % nm if nm else "-> sub_%x" % tgt
        elif mn in ("ret",):
            note = ""
        out.append((ins.address, ins.bytes.hex(), "%s %s" % (mn, ops), note))
        if stop_at_ret and mn == "ret" and len(out) > 3:
            break
        if len(out) >= max_ins:
            break
    return out


def _note_for(self, addr, macho):
    parts = []
    if addr in self.selrefs:
        parts.append('sel:"%s"' % self.selrefs[addr])
    if addr in self.classrefs:
        parts.append('class:%s' % self.classrefs[addr])
    if addr in self.cfstrings:
        parts.append('cfstr:"%s"' % self.cfstrings[addr][:80])
    s = macho.cstr(addr)
    if s and 2 <= len(s) <= 120 and all(9 <= ord(c) < 127 for c in s):
        parts.append('cstr:"%s"' % s)
    nm = self.symbols.get(addr)
    if nm:
        parts.append('sym:%s' % nm)
    if addr in self.classrefs:
        pass
    return " ".join(parts)


def _note_for_slot(self, addr):
    if addr in self.selrefs:
        return 'slot=sel:"%s"' % self.selrefs[addr]
    if addr in self.classrefs:
        return 'slot=class:%s' % self.classrefs[addr]
    return ""


Resolver.note_for = _note_for
Resolver.note_for_slot = _note_for_slot


def dump_function(path, addr, max_ins=400):
    m = MachO(path)
    res = Resolver(m)
    for a, b, t, note in annotate(res, m, addr, max_ins):
        print("0x%08x  %-10s %-46s %s" % (a, b, t, note))


if __name__ == "__main__":
    dump_function(os.path.join(WORK, "target.dylib"), int(sys.argv[1], 16),
                  int(sys.argv[2]) if len(sys.argv) > 2 else 400)
