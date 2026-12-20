# get-dbghelp.ps1 -- put a 64-bit dbghelp.dll next to tools/bin/windows/pdb_dump.exe
#
# Only the build machine needs this: pdb_dump reads engine.pdb at link time to
# build crash.sym. Nothing at runtime depends on dbghelp.
#
# The dll is copied from this machine (System32 or the Windows SDK debuggers)
# and used locally only. It is NOT committed to the repo and must not be
# redistributed with the game: dbghelp.dll is not on the Windows SDK
# redistributable list.

$ErrorActionPreference = 'Stop'
# script lives in tools/sym/windows/, the dll goes to tools/bin/windows/
$toolsRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$bin = Join-Path (Join-Path $toolsRoot 'bin') 'windows'
$dst = Join-Path $bin 'dbghelp.dll'

if (Test-Path $dst) {
    Write-Host "already present: $dst"
    exit 0
}

function Test-X64([string]$path) {
    try {
        $fs = [IO.File]::OpenRead($path)
        $br = New-Object IO.BinaryReader($fs)
        $fs.Seek(0x3C, 'Begin') | Out-Null
        $pe = $br.ReadInt32()
        $fs.Seek($pe + 4, 'Begin') | Out-Null
        $machine = $br.ReadUInt16()
        $br.Close(); $fs.Close()
        return $machine -eq 0x8664
    } catch {
        return $false
    }
}

$candidates = New-Object System.Collections.Generic.List[string]
$candidates.Add((Join-Path $env:SystemRoot 'System32\dbghelp.dll'))

$sdkDebuggers = "${env:ProgramFiles(x86)}\Windows Kits\10\Debuggers"
if (Test-Path $sdkDebuggers) {
    Get-ChildItem $sdkDebuggers -Recurse -Filter dbghelp.dll -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -match '\\x64\\' } |
        ForEach-Object { $candidates.Add($_.FullName) }
}

foreach ($c in $candidates) {
    if (-not (Test-Path $c)) { continue }
    if (-not (Test-X64 $c)) {
        Write-Host "skip (not 64-bit): $c"
        continue
    }
    if (-not (Test-Path $bin)) { New-Item -ItemType Directory -Path $bin | Out-Null }
    Copy-Item $c $dst -Force
    Write-Host "copied: $c"
    Write-Host "     -> $dst"
    Write-Host "Rebuild to refresh crash.sym."
    exit 0
}

Write-Host @"
No 64-bit dbghelp.dll found on this machine.

Install the Windows SDK debuggers (pick "Debugging Tools for Windows"):

  https://developer.microsoft.com/windows/downloads/windows-sdk/

or run the installer quietly with only that component:

  winsdksetup.exe /features OptionId.WindowsDesktopDebuggers /quiet

Then re-run this script. Alternatively copy C:\Windows\System32\dbghelp.dll
from any normal 64-bit Windows 10/11 to:

  $dst

Nothing here is required for building or running the game -- it only restores
symbol names (Class.method():line) in crash reports.
"@
exit 1
