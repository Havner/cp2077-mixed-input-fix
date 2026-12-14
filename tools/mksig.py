"""Print a masked byte signature for a code range, as used by main.cpp's
inlined-writer signatures (WriterSig_*).

    mksig.py 0xSTART 0xEND

Wildcards (??): the rel32 of every `call rel32` and every rip-relative
displacement; all other bytes are exact. For the 2.51 writer block the range
is the block plus the two exit instructions Detours relocates:
    mksig.py 0x14396d28c 0x14396d3ce
"""
import sys

import cp77


def main():
    start, end = (int(a, 16) for a in sys.argv[1:3])
    b = cp77.Binary()
    raw = bytearray(b.read(start, end - start))
    mask = [True] * len(raw)
    for x in b.disasm(start, end):
        o = x.address - start
        if x.bytes[0] == 0xE8:
            for i in range(1, 5):
                mask[o + i] = False
        if 'rip' in x.op_str:
            for i in range(4):
                mask[o + x.disp_offset + i] = False
            print(f'// rip-relative at +{o:#x}: {x.mnemonic} {x.op_str}')
    toks = [f'{v:02X}' if m else '??' for v, m in zip(raw, mask)]
    print(f'// {len(raw)} bytes, {mask.count(False)} wildcarded')
    for i in range(0, len(toks), 24):
        print(f'    "{" ".join(toks[i:i + 24])} "')


if __name__ == '__main__':
    main()
