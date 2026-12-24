#!/usr/bin/env python3
"""Turn an iOS IPA into the ph_target JSON that esp.mm loads.

Pipeline: unzip -> global-metadata.dat + app binary -> Il2CppDumper -> dump.cs ->
rank classes that look like an entity registry -> write ph_target JSON.

An encrypted App Store binary still yields class and field names: the metadata file is
plaintext and the dumper only needs the binary's load commands and symbol table, which
are not encrypted. Names are enough to fill ph_target; packet offsets are a separate job
(frida_find_fields.js on the device).

usage:
  python make_target.py --ipa ff.ipa [--dump dump.cs] [--out ph_target.json]
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
DUMPER = HERE / 'bin' / 'il2cppdumper' / 'Il2CppDumper.dll'

ENTITY_HINT = re.compile(r'player|entity|character|unit|actor|avatar|enemy|agent', re.I)
REGISTRY_HINT = re.compile(r'player|entity|character|unit|actor|manager|registry|list|all|game|controller', re.I)


def run_dumper(binary: Path, metadata: Path, outdir: Path) -> str:
    if not DUMPER.exists():
        sys.exit(f'il2cpp dumper missing: {DUMPER}')
    env = dict(os.environ, DOTNET_ROLL_FORWARD='LatestMajor')
    cmd = ['dotnet', str(DUMPER), str(binary), str(metadata), str(outdir)]
    print('  ' + ' '.join(cmd))
    p = subprocess.run(cmd, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=600)
    dump = outdir / 'dump.cs'
    if not dump.exists():
        tail = (p.stdout or '')[-800:] + (p.stderr or '')[-800:]
        sys.exit(f'dumper produced no dump.cs\n{tail}')
    return dump.read_text(encoding='utf-8', errors='replace')


def strip_ns(name: str) -> str:
    return name.split('.')[-1].split('<')[0]


def parse_classes(dump: str):
    """Yield (class_name, namespace, [(field_type, field_name)]) from dump.cs."""
    cls_re = re.compile(r'^\s*(?:public|private|internal|protected)?\s*(?:sealed\s+|abstract\s+|partial\s+)*class\s+([\w`<>]+)\s*(?://\s*(.*))?$')
    ns_re = re.compile(r'Namespace:\s*([\w.]+)')
    field_re = re.compile(r'^\s*(?:public|private|internal|protected)?\s*(?:static\s+|readonly\s+|const\s+)*([\w.<>\[\],`]+)\s+([\w<>]+)\s*;\s*(?://\s*(0x[0-9A-Fa-f]+))?')
    cur = None
    for line in dump.splitlines():
        m = cls_re.match(line)
        if m:
            if cur:
                yield cur
            ns = ''
            if m.group(2):
                nsm = ns_re.search(m.group(2))
                if nsm:
                    ns = nsm.group(1)
            cur = [m.group(1), ns, []]
            continue
        if cur is None:
            continue
        if line.strip().startswith('}'):
            yield cur
            cur = None
            continue
        fm = field_re.match(line)
        if fm:
            cur[2].append((fm.group(1), fm.group(2)))
    if cur:
        yield cur


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument('--ipa', type=Path)
    ap.add_argument('--dump', type=Path, help='reuse an existing dump.cs')
    ap.add_argument('--out', type=Path, default=HERE / 'ph_target.json')
    a = ap.parse_args()

    if a.dump:
        dump_text = a.dump.read_text(encoding='utf-8', errors='replace')
    else:
        if not a.ipa:
            return print('need --ipa or --dump') or 2
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            print(f'unzip {a.ipa}')
            with zipfile.ZipFile(a.ipa) as z:
                z.extractall(work)
            app = next(work.glob('Payload/*.app'), None) or sys.exit('no Payload/*.app')
            meta = next(app.rglob('global-metadata.dat'), None)
            if meta is None:
                return print('no global-metadata.dat: not a Unity il2cpp IPA') or 1
            print(f'  metadata: {meta.relative_to(work)}  {meta.stat().st_size/1024:.0f} KB')

            exe_name = None
            import plistlib
            with open(app / 'Info.plist', 'rb') as f:
                exe_name = plistlib.load(f).get('CFBundleExecutable')
            candidates = list(app.glob('Frameworks/UnityFramework.framework/UnityFramework')) + [app / exe_name]
            binary = next((c for c in candidates if c.exists()), None)
            if binary is None:
                return print('app binary not found') or 1
            dump_text = run_dumper(binary, meta, work / 'out')
            (HERE / 'dump.cs').write_text(dump_text, encoding='utf-8')
            print(f'  dump.cs written next to this tool ({len(dump_text)} bytes)')

    classes = list(parse_classes(dump_text))
    print(f'  {len(classes)} classes parsed')

    # registry candidates: a class holding a List<T> where T looks like an entity
    scored = []
    for name, ns, fields in classes:
        for ftype, fname in fields:
            m = re.match(r'(?:System\.Collections\.Generic\.)?List<([\w.]+)>', ftype)
            if not m:
                continue
            item = strip_ns(m.group(1))
            if not ENTITY_HINT.search(item):
                continue
            score = 0
            score += 3 if REGISTRY_HINT.search(name) else 0
            score += 2 if re.search(r'all|list|players|entities', fname, re.I) else 0
            score += 1 if ns in ('', 'Assembly-CSharp') else 0
            scored.append((score, name, ns, fname, item))
    scored.sort(reverse=True)

    print('\nregistry candidates (class / field / entity):')
    for score, name, ns, fname, item in scored[:10]:
        print(f'  {score:>2}  {ns + "." if ns else ""}{name}  â†’  List<{item}> {fname}')

    if not scored:
        print('\nno List<player-ish> field found. the entity source may be an array, a dictionary,')
        print('or a renderer-side list; open dump.cs and search for the class that owns the HUD.')
        return 1

    score, name, ns, fname, item = scored[0]
    target = {
        'image': 'Assembly-CSharp',
        'ns': ns or '',
        'entity': item,
        'list_class': name,
        'list_field': fname,
        'cam_image': 'UnityEngine.CoreModule',
        'cam_ns': 'UnityEngine',
        'cam_class': 'Camera',
        'head': 1.75,
        'range': 300,
        '_confidence': score,
        '_alternatives': [
            {'list_class': n, 'list_field': f, 'entity': i, 'score': s}
            for s, n, _, f, i in scored[1:6]
        ],
    }
    a.out.write_text(json.dumps(target, indent=2), encoding='utf-8')
    print(f'\nwrote {a.out}')
    print('drop it into NSUserDefaults as ph_target (see esp.mm load_config) and verify one pass in-game.')
    return 0


if __name__ == '__main__':
    sys.exit(main())

