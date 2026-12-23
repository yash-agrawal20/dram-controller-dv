#!/usr/bin/env bash
# env.sh: tool locations for the bash flows (UVM build/run, formal, mutation). Source it; do not run it.
#
# Run every flow from the junction (%USERPROFILE%\dv-tools\dram-controller-dv, made by env.ps1 or
# below), never from the real path: the apostrophe in Winter'26 breaks make, ABC and Git Bash
# path handling. MC_ROOT is the junction; WORK_ROOT holds build copies (no spaces, no quotes).
#
# Every location can be overridden from the caller's environment.

: "${DV_TOOLS:=$HOME/dv-tools}"
: "${MC_ROOT:=$DV_TOOLS/dram-controller-dv}"
: "${OSS_CAD:=$DV_TOOLS/oss-cad-suite}"
: "${UVM_HOME:=$DV_TOOLS/verilator-src/test_regress/t/uvm}"   # uvm_pkg_all_v2020_3_2_nodpi.svh
: "${GCC_BIN:=$HOME/scoop/apps/gcc/current/bin}"               # GCC 13 (scoop)
: "${WORK_ROOT:=$DV_TOOLS/work-mc}"
# A caller that went through a Windows program (Python subprocess) hands these back as C:/...
# paths; the colon would split PATH entries, so normalise to POSIX form on Git Bash.
if command -v cygpath >/dev/null 2>&1; then
  DV_TOOLS="$(cygpath -u "$DV_TOOLS")"; MC_ROOT="$(cygpath -u "$MC_ROOT")"
  OSS_CAD="$(cygpath -u "$OSS_CAD")";   UVM_HOME="$(cygpath -u "$UVM_HOME")"
  GCC_BIN="$(cygpath -u "$GCC_BIN")";   WORK_ROOT="$(cygpath -u "$WORK_ROOT")"
fi
case "$MC_ROOT" in *"'"*) echo "env.sh: MC_ROOT must not contain an apostrophe: $MC_ROOT" >&2; return 1 ;; esac
[[ -d "$MC_ROOT/rtl" ]] || { echo "env.sh: $MC_ROOT is missing; dot-source scripts/env.ps1 once to make the junction" >&2; return 1; }
export DV_TOOLS MC_ROOT OSS_CAD UVM_HOME GCC_BIN WORK_ROOT

if command -v cygpath >/dev/null 2>&1; then
  VERILATOR_ROOT="$(cygpath -m "$OSS_CAD/share/verilator")"
else
  VERILATOR_ROOT="$OSS_CAD/share/verilator"
fi
export VERILATOR_ROOT

# Two PATH orders (see the MooresLab bridge flow):
#  build: GCC first, so make/g++ come from the C++ toolchain;
#  run:   suite bin+lib first, so z3 (randomize()) loads its own runtime DLLs.
path_build() { export PATH="$GCC_BIN:$HOME/scoop/shims:$PATH:$OSS_CAD/bin:$OSS_CAD/lib"; }
path_run()   { export PATH="$OSS_CAD/bin:$OSS_CAD/lib:$PATH"; }

# Windows commit memory free (GB), used to choose build parallelism (host has 7.4 GB RAM).
free_commit_gb() {
  powershell -NoProfile -Command \
    "[math]::Floor((Get-CimInstance Win32_OperatingSystem).FreeVirtualMemory/1MB)" 2>/dev/null | tr -d '\r'
}
