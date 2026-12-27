# Environment (recorded 2026-12-22)

Windows 11 host, 7.4 GB RAM. Everything runs natively on Windows except Ramulator 2.1, which runs in
Docker inside WSL Ubuntu.

| Tool | Version | Where |
|---|---|---|
| OSS CAD Suite | 2026-11-30 | `%USERPROFILE%\dv-tools\oss-cad-suite` |
| Verilator | 5.055 devel (rev v5.054-449) | suite |
| Accellera UVM | 2020.3.2, single-file no-DPI build | `dv-tools\verilator-src\test_regress\t\uvm` |
| Yosys | 0.71+140, with the yosys-slang plugin (`-m slang`, `read_slang`) | suite |
| SymbiYosys | v0.71-7 | suite |
| Solvers | Yices 2.8.0, Bitwuzla 0.9.1, Boolector 3.2.4, ABC (yosys-abc) | suite |
| GCC / make | 13.2.0 / GNU Make 4.4.1 (scoop), for the Verilator C++ builds | `%USERPROFILE%\scoop` |
| CMake | 3.25.2 | |
| Python | 3.13.5 in `.venv`: numpy 2.5.5, pandas 3.1.2, matplotlib 3.11.2, PyYAML 6.0.5 | repo `.venv` |
| Docker Engine | 29.6.1, in WSL Ubuntu | WSL |
| Ramulator 2.1 | CMU-SAFARI/ramulator2 @ 7bead6c, image `mc-ramulator2:7bead6c` | `perf/ramulator/Dockerfile` |
| Ramulator 1 | CMU-SAFARI/ramulator @ 214f635 (LPDDR4-3200 timing source only) | `dv-tools\perf-src\ramulator1` |
| DRAMSim3 | umd-memsys/DRAMSim3 @ 2981759 (second-opinion timing values) | `dv-tools\perf-src\DRAMSim3` |

## Setup rules (learned on the GLS and bridge projects)

- **Use the junction.** `. .\scripts\env.ps1` creates `%USERPROFILE%\dv-tools\dram-controller-dv` pointing
  at the repo. The real path's apostrophe (`Winter'26`) breaks make, ABC and Git Bash path handling, so
  every bash flow runs from the junction: `cd ~/dv-tools/dram-controller-dv`.
- **PATH order.** Builds put GCC first. Runs put the suite's `bin` and `lib` first, or z3 loads GCC's
  DLLs and every `randomize()` fails. `scripts/env.sh` has `path_build` and `path_run` for this.
- **Native Yosys needs `C:/...` paths**, not `/c/...`: pass `$(cygpath -m ...)`.
- **Yosys front end = yosys-slang.** Plain `read_verilog -sv` rejects `import pkg::*;` inside a module body.
  slang accepts the full RTL style, and the bridge's formal flow already used it.
- **UVM builds:** `-O0` and `-j1` unless at least 4 GB of commit is free. The single-file UVM defines the
  macros, so do not `include "uvm_macros.svh"`.
- **WSL commands go in script files**, run as `wsl -d Ubuntu -e bash /mnt/c/Users/<you>/dv-tools/dram-controller-dv/<script>`
  (quoting through PowerShell breaks).
- **Ramulator 2.1 natively on Windows (MinGW) fails.** A header is missing `<cstdint>` (forcing the include
  fixes that), and `config.cpp` passes a `std::filesystem::path` where Windows needs a `std::string`.
  Rather than patch the simulator, it runs unmodified in Docker (`perf/ramulator/`).
- **Ramulator 2.1 trace replay (Stage 9).** Use the load/store frontend with unique flat addresses
  (`perf/ramulator/replay.py`), not ReadWriteTrace: ReadWriteTrace leaves each request's flat address at -1,
  and the controller keys write coalescing and read forwarding on it, so writes after the first are absorbed.
- **Python scripts that call bash use the junction path** (`perf/run_study.py` sets ROOT to
  `%USERPROFILE%\dv-tools\dram-controller-dv`); `Path(__file__).resolve()` returns the real path, whose
  apostrophe bash mangles.

## Smoke tests (Stage 1 gate)

| Command | Checks |
|---|---|
| `bash scripts/smoke.sh` | gen_cfg up to date; per profile: Verilator lint `-Wall`, a Verilator run that prints all values and compares them with the JSON, and Yosys (slang) read; sby prove (k-induction) + cover |
| `bash scripts/smoke_uvm.sh [DDR4\|LPDDR4\|HBM2]` | UVM run with constrained random (z3), dist, covergroup closure, config_db, profile package |
| `wsl -d Ubuntu -e bash .../perf/ramulator/smoke.sh` | Ramulator 2.1 example config runs (it prints DDR4-2400R timings equal to `cfg/ddr4_2400.yaml`) |
