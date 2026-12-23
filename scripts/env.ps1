# Dot-source from the repo:   . .\scripts\env.ps1
#
# 1. The real repo path contains an apostrophe (Winter'26). ABC (inside Yosys), make and POSIX
#    shells treat it as a quote, so all work runs through an apostrophe-free directory junction
#    ($env:MC_LINK, default %USERPROFILE%\dv-tools\dram-controller-dv). It is created on first use
#    (no admin needed); deleting the junction never touches the repo.
# 2. Puts the OSS CAD Suite (Verilator, Yosys, sby, solvers, GTKWave) first in PATH, so z3 loads
#    its own DLLs (with GCC first, z3 fails and every randomize() returns 0).
#    Override its location with $env:OSS_CAD_SUITE.
# 3. Activates the project venv and cd's into the junction.
$Real = Split-Path -Parent $PSScriptRoot
$Link = if ($env:MC_LINK) { $env:MC_LINK } else { "$env:USERPROFILE\dv-tools\dram-controller-dv" }
if ($Link.Contains("'")) { throw "MC_LINK must not contain an apostrophe: $Link" }
if (-not (Test-Path $Link)) {
    New-Item -ItemType Junction -Path $Link -Target $Real | Out-Null
    Write-Host "created junction $Link -> $Real"
}
$Suite = if ($env:OSS_CAD_SUITE) { $env:OSS_CAD_SUITE } else { "$env:USERPROFILE\dv-tools\oss-cad-suite" }
if (-not (Test-Path "$Suite\bin\yosys.exe")) { throw "OSS CAD Suite not found at $Suite (set `$env:OSS_CAD_SUITE)" }
$env:OSS_CAD_SUITE = $Suite
$env:MC_ROOT = $Link
if (-not ($env:PATH.StartsWith("$Suite\bin;"))) { $env:PATH = "$Suite\bin;$Suite\lib;$env:PATH" }
# `verilator` in the suite is a Perl wrapper PowerShell cannot run; verilator_bin needs VERILATOR_ROOT.
$env:VERILATOR_ROOT = "$Suite\share\verilator"
function global:verilator { & "$env:OSS_CAD_SUITE\bin\verilator_bin.exe" @args }
Set-Location $Link
. "$Link\.venv\Scripts\Activate.ps1"
Write-Host "dram-controller-dv env: root=$Link  suite=$Suite"
