#!/usr/bin/env python3
"""Inject Phantom.dylib into an iOS app binary (and drop the file into Frameworks/).

Why this exists: signers (ESIGN, FLKsigner, Sideloadly) can sign anything, but the
load command has to be added to the Mach-O first. Doing it here keeps the device-side
tool to one job, and works from Windows.

What it does per slice (arm64, arm64e):
  - adds LC_LOAD_DYLIB(@"@executable_path/Frameworks/<name>")
  - copies the dylib into Payload/<App>.app/Frameworks/
  - repacks the IPA

The existing code signature becomes stale the moment the file changes -- that is
expected, the signer rewrites it. Never install the output unsigned.

usage:
  python inject_dylib.py --ipa in.ipa --dylib Phantom.dylib --out out.ipa
  python inject_dylib.py --binary Payload/App.app/App --dylib Phantom.dylib
"""
from __future__ import annotations

import argparse
import plistlib
import shutil
import sys
import tempfile
import zipfile
from pathlib import Path

try:
    import lief
except ImportError:
    sys.exit('missing dependency: python -m pip install lief')


def align8(n: int) -> int:
    return (n + 7) & ~7


def inject(binary_path: Path, load_path: str, dry: bool = False) -> int:
    """Add the load command to every slice. Returns the slice count."""
    fat = lief.MachO.parse(str(binary_path))
    slices = list(fat)
    if not slices:
        raise RuntimeError(f'no Mach-O slices parsed in {binary_path}')

    for s in slices:
        existing = [c for c in s.commands if isinstance(c, lief.MachO.DylibCommand)]
        if any(load_path == c.name for c in existing):
            print(f'  {s.header.cpu_type.name}: already loads {load_path}')
            continue
        s.add_library(load_path)
        print(f'  {s.header.cpu_type.name}: added {load_path}')

    if not dry:
        fat.write(str(binary_path))
        # verify against the file on disk, not the in-memory object
        recheck = lief.MachO.parse(str(binary_path))
        for s in recheck:
            names = [c.name for c in s.commands if isinstance(c, lief.MachO.DylibCommand)]
            if load_path not in names:
                raise RuntimeError(f'{s.header.cpu_type.name}: load command missing after write')
    return len(slices)


def repack(src_dir: Path, out: Path) -> None:
    if out.exists():
        out.unlink()
    with zipfile.ZipFile(out, 'w', zipfile.ZIP_DEFLATED) as z:
        for p in sorted(src_dir.rglob('*')):
            z.write(p, p.relative_to(src_dir).as_posix())
    print(f'  wrote {out}  ({out.stat().st_size / (1024*1024):.1f} MB)')


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument('--ipa', type=Path, help='input IPA (already decrypted)')
    ap.add_argument('--binary', type=Path, help='or: path to the app binary directly')
    ap.add_argument('--dylib', type=Path, required=True, help='Phantom.dylib to inject')
    ap.add_argument('--out', type=Path, help='output IPA (required with --ipa)')
    ap.add_argument('--name', default=None, help='name inside Frameworks/ (default: dylib filename)')
    ap.add_argument('--dry-run', action='store_true', help='parse and report, do not write')
    a = ap.parse_args()

    if not a.dylib.exists():
        return print(f'no such dylib: {a.dylib}') or 1
    name = a.name or a.dylib.name
    load_path = f'@executable_path/Frameworks/{name}'

    if a.binary:
        print(f'inject into {a.binary}')
        n = inject(a.binary, load_path, a.dry_run)
        print(f'ok: {n} slice(s)')
        return 0

    if not a.ipa or not a.out:
        return print('need --ipa and --out (or --binary)') or 1

    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        with zipfile.ZipFile(a.ipa) as z:
            z.extractall(work)
            encrypted = [i.filename for i in z.infolist() if i.filename.startswith('Payload/') and i.file_size > 50 * 1024 * 1024]
        app = next(work.glob('Payload/*.app'), None)
        if app is None:
            return print('no Payload/*.app inside the IPA') or 1

        with open(app / 'Info.plist', 'rb') as f:
            info = plistlib.load(f)
        exe = app / info['CFBundleExecutable']
        print(f'app: {app.name}  exe: {exe.name}  bundle: {info.get("CFBundleIdentifier")}')
        if not exe.exists():
            return print(f'executable missing: {exe}') or 1

        # A FairPlay-encrypted main binary will not survive re-signing: LC_ENCRYPTION_INFO
        # cryptid stays 1 and the loader runs it as ciphertext. Catch it before signing.
        fat = lief.MachO.parse(str(exe))
        for s in fat:
            enc = next((c for c in s.commands if isinstance(c, lief.MachO.EncryptionInfo)), None)
            if enc is not None and enc.crypt_id != 0:
                return print(
                    f'ENCRYPTED: {s.header.cpu_type.name} has cryptid={enc.crypt_id}. '
                    'This IPA is not decrypted; dump it from a jailbroken device first.') or 1

        fw = app / 'Frameworks'
        fw.mkdir(exist_ok=True)
        shutil.copy2(a.dylib, fw / name)
        print(f'  copied {name} -> Frameworks/')

        print('inject:')
        inject(exe, load_path, a.dry_run)

        if not a.dry_run:
            repack(work, a.out)
            print('now sign it with ESIGN / FLKsigner / Sideloadly. unsigned output will not launch.')
    return 0


if __name__ == '__main__':
    sys.exit(main())
