#!/usr/bin/env python3
"""Clear the LC_ENCRYPTION_INFO cryptid on a COPY of an app binary.

The App Store binary keeps its code pages encrypted, but the load commands, the symbol
table and the __DATA sections are plaintext. Il2CppDumper refuses a binary whose
cryptid is 1 even though everything it actually reads is readable, so analysis gets a
header-patched copy.

This is NOT decryption: the code pages stay ciphertext, the result will not run, and it
must never be installed. It exists so `make_target.py` can reach the il2cpp registration
tables that live outside __TEXT.

usage: python strip_cryptid.py in-binary out-binary
"""
import sys
from pathlib import Path

import lief


def main() -> int:
    src, dst = Path(sys.argv[1]), Path(sys.argv[2])
    fat = lief.MachO.parse(str(src))
    patched = 0
    for s in fat:
        for cmd in s.commands:
            if isinstance(cmd, lief.MachO.EncryptionInfo):
                print(f'  {s.header.cpu_type.name}: cryptid {cmd.crypt_id} -> 0 '
                      f'(cryptoff=0x{cmd.crypt_offset:x} cryptsize=0x{cmd.crypt_size:x})')
                cmd.crypt_id = 0
                patched += 1
    if patched == 0:
        print('  no encryption command: nothing to patch (already plaintext)')
        return 0
    fat.write(str(dst))
    print(f'  wrote {dst} ({dst.stat().st_size/1024/1024:.1f} MB)')
    return 0


if __name__ == '__main__':
    sys.exit(main())
