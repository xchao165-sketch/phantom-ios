# get_ipa.ps1 - pull the App Store IPA for a bundle id and report whether it is usable.
#
#   .\get_ipa.ps1 -Bundle com.garena.ffvn                 # download + inspect
#   .\get_ipa.ps1 -Bundle com.garena.ffvn -Out ff.ipa
#   .\get_ipa.ps1 -Inspect ff.ipa                         # only inspect an existing file
#
# ipatool needs an Apple ID that has downloaded the app at least once:
#   .\ipatool.exe auth login --email <id> --password <pass>   (2FA prompt follows)
#
# What "usable" means:
#   cryptid=0  -> injectable (Phantom.dylib can be added and re-signed)
#   cryptid=1  -> NOT injectable. Still fine for il2cpp metadata (class/field names),
#                 which is all ph_target needs.

param(
    [string]$Bundle = 'com.garena.ffvn',
    [string]$Out,
    [string]$Inspect,
    [switch]$Purchase
)

$ErrorActionPreference = 'Stop'
$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
$Ipatool = Join-Path $Here 'bin\ipatool.exe'
$Python = 'python'

function Inspect-Ipa([string]$path) {
    Write-Host "== inspect $path"
    $py = @'
import sys, zipfile
from pathlib import Path
import lief

ipa = Path(sys.argv[1])
with zipfile.ZipFile(ipa) as z:
    names = z.namelist()
    app = next((n.split('/')[1] for n in names if n.startswith('Payload/') and n.endswith('.app/')), None)
    meta = [n for n in names if n.endswith('global-metadata.dat')]
    print(f'  app: {app}')
    if meta:
        print(f'  il2cpp metadata: {meta[0]}  {z.getinfo(meta[0]).file_size/1024:.0f} KB')
    else:
        print('  il2cpp metadata: none (not a Unity il2cpp app, or stripped)')
    main = [n for n in names if n.startswith('Payload/') and n.count('/') >= 2 and not n.endswith('/')]
    # the app binary is the one named after the .app
    exe = f'Payload/{app}/{app[:-4]}' if app else None
    if exe and exe in names:
        tmp = Path(sys.argv[2]) / 'inspect_exe'
        tmp.parent.mkdir(parents=True, exist_ok=True)
        tmp.write_bytes(z.read(exe))
        try:
            fat = lief.MachO.parse(str(tmp))
            for s in fat:
                enc = next((c for c in s.commands if isinstance(c, lief.MachO.EncryptionInfo)), None)
                cid = enc.crypt_id if enc is not None else 0
                print(f'  {s.header.cpu_type.name}: cryptid={cid}  ' + ('INJECTABLE' if cid == 0 else 'ENCRYPTED - needs a decrypted dump to inject'))
        except Exception as e:
            print(f'  binary parse failed: {e}')
        finally:
            tmp.unlink(missing_ok=True)
'@
    $tmpFile = Join-Path $env:TEMP 'inspect_ipa.py'
    Set-Content -LiteralPath $tmpFile -Value $py -Encoding utf8
    & $Python $tmpFile $path $env:TEMP
}

if ($Inspect) {
    Inspect-Ipa (Resolve-Path $Inspect)
    return
}

if (-not (Test-Path $Ipatool)) { throw "ipatool missing at $Ipatool" }
if (-not $Out) { $Out = Join-Path (Get-Location) "$Bundle.ipa" }
if (Test-Path $Out) { throw "output exists: $Out (move it first)" }

$args = @('download', '-b', $Bundle, '-o', $Out)
if ($Purchase) { $args += '--purchase' }
Write-Host "== ipatool $($args -join ' ')"
& $Ipatool @args
if (-not (Test-Path $Out)) { throw "download did not produce $Out" }

Inspect-Ipa (Resolve-Path $Out)
Write-Host ''
Write-Host "next:"
Write-Host "  metadata / ph_target : python .\make_target.py --ipa `"$Out`""
Write-Host "  inject (needs cryptid=0): python .\inject_dylib.py --ipa `"$Out`" --dylib Phantom.dylib --out ff-phantom.ipa"
