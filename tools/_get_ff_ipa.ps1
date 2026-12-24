# _get_ff_ipa.ps1 - Apple ID login -> download the Free Fire IPA -> inspect it.
#
# ipatool encrypts its saved account with a keychain passphrase. Left empty it prompts
# on a TTY, which breaks unattended runs, so every call passes -KeyPass explicitly.
# Login still needs a real console for 2FA: run this from GET-FF-IPA.cmd.

param(
    [string]$Email,
    [string]$Password,
    [string]$Bundle = 'com.garena.ffvn',
    [string]$Out = 'D:\ff.ipa',
    [string]$KeyPass = 'phantom-keychain',
    [switch]$InspectOnly
)

$ErrorActionPreference = 'Continue'
$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
$Ipatool = Join-Path $Here 'bin\ipatool.exe'
if (-not (Test-Path $Ipatool)) { throw "ipatool missing: $Ipatool" }

function Run-Ipatool {
    param([string[]]$IpaArgs)
    $all = @($IpaArgs) + @("--keychain-passphrase=$KeyPass")
    $out = & $Ipatool @all 2>&1 | Out-String
    return $out
}

$driveLetter = ($Out -split ':')[0]
$drv = Get-PSDrive -Name $driveLetter -ErrorAction SilentlyContinue
if ($drv) {
    $freeGB = [math]::Round($drv.Free / 1GB, 1)
    Write-Host ("{0}: free {1} GB" -f $driveLetter, $freeGB)
    if ($drv.Free -lt 3GB) { throw "need ~3 GB free on $driveLetter (FF IPA is 1.5-2 GB)" }
}

if (-not $InspectOnly) {
    $who = Run-Ipatool @('auth', 'info')
    $loggedIn = $who -match '@' -and $who -notmatch 'ERR'

    if ($loggedIn) {
        Write-Host ('logged in: ' + (($who -split "`n" | Where-Object { $_ -match '@' } | Select-Object -First 1).Trim()))
    } else {
        if (-not $Email) {
            $Email = Read-Host 'Apple ID email'; if ($Email) { $Email = $Email.Trim() }
            if (-not $Email) { Write-Host '[LOI] email trong.'; exit 2 }
        }
        if (-not $Password) {
            $sec = Read-Host "Password for $Email" -AsSecureString
            $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
            try { $Password = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
            finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
        }
        if (-not $Password) { Write-Host '[LOI] mat khau trong.'; exit 2 }

        Write-Host "== login $Email"
        $login = Run-Ipatool @('auth', 'login', '-e', $Email, '-p', $Password)

        if ($login -match 'success=1|success.*true') {
            Write-Host 'logged in.'
        } elseif ($login -match '2FA|two-factor|auth-code|verification|2fa') {
            $code = (Read-Host '2FA code (6 digits)').Trim()
            $login = Run-Ipatool @('auth', 'login', '-e', $Email, '-p', $Password, '--auth-code', $code)
            if ($login -match 'success=1|success.*true') { Write-Host 'logged in with 2FA.' }
            else { Write-Host $login; Write-Host '[LOI] dang nhap that bai.'; exit 3 }
        } else {
            Write-Host $login
            Write-Host '[LOI] dang nhap that bai.'
            exit 3
        }
    }

    if (Test-Path $Out) { Write-Host "[LOI] da co file: $Out (doi ten truoc)"; exit 4 }
    Write-Host "== download $Bundle -> $Out"
    $dl = Run-Ipatool @('download', '-b', $Bundle, '--purchase', '-o', $Out)
    Write-Host $dl
    if (-not (Test-Path $Out)) { Write-Host '[LOI] tai that bai.'; exit 5 }
    Write-Host ('downloaded {0:N0} MB' -f ((Get-Item $Out).Length / 1MB))
}

if (-not (Test-Path $Out)) { Write-Host "[LOI] khong thay $Out"; exit 6 }

Write-Host "== inspect $Out"
$probe = @'
import sys, zipfile
from pathlib import Path
import lief

ipa = Path(sys.argv[1])
with zipfile.ZipFile(ipa) as z:
    names = z.namelist()
    app = next((n.split('/')[1] for n in names if n.startswith('Payload/') and n.endswith('.app/')), None)
    print(f'  app: {app}')
    meta = [n for n in names if n.endswith('global-metadata.dat')]
    if meta:
        print(f'  il2cpp metadata: {z.getinfo(meta[0]).file_size/1024:.0f} KB -> ph_target possible')
    else:
        print('  il2cpp metadata: none')
    if not app:
        sys.exit(0)
    exe = f'Payload/{app}/{app[:-4]}'
    if exe not in names:
        print(f'  executable not found: {exe}')
        sys.exit(0)
    tmp = Path(sys.argv[2]) / 'probe_exe'
    tmp.write_bytes(z.read(exe))
    try:
        for s in lief.MachO.parse(str(tmp)):
            enc = next((c for c in s.commands if isinstance(c, lief.MachO.EncryptionInfo)), None)
            cid = enc.crypt_id if enc is not None else 0
            print(f'  {s.header.cpu_type.name}: cryptid={cid}  ' +
                  ('INJECTABLE' if cid == 0 else 'ENCRYPTED -> can only give ph_target, not an injectable IPA'))
    finally:
        tmp.unlink(missing_ok=True)
'@
$tmpPy = Join-Path $env:TEMP 'inspect_ff.py'
Set-Content -LiteralPath $tmpPy -Value $probe -Encoding utf8
& python $tmpPy $Out $env:TEMP

Write-Host ''
Write-Host 'next:'
Write-Host "  python `"$Here\make_target.py`" --ipa `"$Out`""
return 0

