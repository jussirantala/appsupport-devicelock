"""Patch a method in a stored (uncompressed) dex inside a jar to `const/4 v0, <val>; return v0`.
usage: dexpatch.py in.jar out.jar 'Lpkg/Class;' methodName proto_shorty [value] [--dry]
Matches every method with that class/name/shorty. Rest of body is filled with nop."""
import sys, zipfile, struct, zlib, hashlib

def uleb(b, o):
    r = s = 0
    while True:
        x = b[o]; o += 1
        r |= (x & 0x7f) << s; s += 7
        if x < 0x80:
            return r, o

def find(b, cls, meth, shorty):
    sid_n, sid_o, tid_n, tid_o, pid_n, pid_o = struct.unpack_from('<6I', b, 56)
    mid_n, mid_o, cd_n, cd_o = struct.unpack_from('<4I', b, 88)
    def s(i):
        o = struct.unpack_from('<I', b, sid_o + 4 * i)[0]
        _, o = uleb(b, o)
        return b[o:b.index(b'\0', o)].decode('utf-8', 'replace')
    def t(i):
        return s(struct.unpack_from('<I', b, tid_o + 4 * i)[0])
    def m(i):
        c, p, n = struct.unpack_from('<HHI', b, mid_o + 8 * i)
        sh = s(struct.unpack_from('<I', b, pid_o + 12 * p)[0])
        return t(c), s(n), sh
    hits = []
    for ci in range(cd_n):
        cls_idx, _, _, _, _, _, data_off, _ = struct.unpack_from('<8I', b, cd_o + 32 * ci)
        if not data_off or t(cls_idx) != cls:
            continue
        o = data_off
        sf, o = uleb(b, o); inf, o = uleb(b, o); dm, o = uleb(b, o); vm, o = uleb(b, o)
        for _ in range(sf + inf):
            _, o = uleb(b, o); _, o = uleb(b, o)
        for cnt in (dm, vm):
            idx = 0
            for _ in range(cnt):
                d, o = uleb(b, o); idx += d
                _, o = uleb(b, o); code, o = uleb(b, o)
                c, n, sh = m(idx)
                if n == meth and sh == shorty and code:
                    hits.append((code, c, n, sh))
    return hits

def main():
    a = [x for x in sys.argv[1:] if x != '--dry']
    dry = '--dry' in sys.argv
    src, dst, cls, meth, shorty = a[:5]
    val = int(a[5]) if len(a) > 5 else 1
    raw = bytearray(open(src, 'rb').read())
    z = zipfile.ZipFile(src)
    done = 0
    for info in z.infolist():
        if not info.filename.endswith('.dex'):
            continue
        assert info.compress_type == 0, 'dex must be stored'
        # M8: assert no data descriptor (flag bit 3) — CRC also lives there
        assert info.flag_bits & 8 == 0, 'data descriptors not supported'
        lh = info.header_offset
        assert raw[lh:lh + 4] == b'PK\x03\x04'
        nl, el = struct.unpack_from('<HH', raw, lh + 26)
        start = lh + 30 + nl + el
        b = raw[start:start + info.file_size]
        hits = find(bytes(b), cls, meth, shorty)
        for code, c, n, sh in hits:
            regs, ins, outs, tries, dbg, ninsns = struct.unpack_from('<4HII', b, code)
            print(f'{info.filename}: {c}->{n} shorty={sh} regs={regs} ins={ins} insns={ninsns} tries={tries} code@{code:#x}')
            # M9: methods with try blocks are unsupported (handler targets land on nops)
            assert tries == 0, 'method has try blocks; unsupported'
            assert regs >= 1 and ninsns >= 2
            p = code + 16
            body = bytearray(2 * ninsns)
            body[0:2] = bytes([0x12, (val & 0xf) << 4])  # const/4 v0, #val
            body[2:4] = bytes([0x0f, 0x00])               # return v0
            b[p:p + 2 * ninsns] = body                    # rest = nop
            done += 1
        if hits:
            b[12:32] = hashlib.sha1(bytes(b[32:])).digest()
            b[8:12] = struct.pack('<I', zlib.adler32(bytes(b[12:])) & 0xffffffff)
            raw[start:start + info.file_size] = b
            crc = zlib.crc32(bytes(b)) & 0xffffffff
            struct.pack_into('<I', raw, lh + 14, crc)
            # M8: walk the real central directory from z.start_dir, compare bytes
            cd = z.start_dir
            for entry in z.infolist():
                nl, el, cl = struct.unpack_from('<HHH', raw, cd + 28)
                if raw[cd + 46:cd + 46 + nl] == info.orig_filename.encode():
                    struct.pack_into('<I', raw, cd + 16, crc)
                    break
                cd += 46 + nl + el + cl
    print('patched methods:', done)
    # M8: exit non-zero if nothing was patched in non-dry mode
    if not dry and done == 0:
        sys.exit('error: no methods patched')
    if done and not dry:
        open(dst, 'wb').write(raw)
        bad = zipfile.ZipFile(dst).testzip()
        if bad is not None:
            sys.exit('zip CRC check FAILED')
        print('zip CRC check ok')

main()
