# Profiler

A small Linux tool for profiling C programs with perf and Valgrind Cachegrind. It reports cycles, cache misses and branch mispredictions, with optional source-line annotations.

## Requirements and installation

Install Python 3, `valgrind`, `perf` and `nm` (binutils). Compile your program with debug information, preferably `-O2 -g`, and do not strip its symbols.

Add this directory to your PATH, for example:

```bash
export PATH="$HOME/dev/Projekt/profiler:$PATH"
```

Adjust the path to your installation and add the command to `~/.bashrc` if you want it to persist.

## Usage

```bash
profile ./a.out < input       # summary and saved reports
profile -a ./a.out < input    # also print source-line annotations
profile -t 30 ./a.out         # Cachegrind timeout: 30 seconds
profile -t ./a.out            # no Cachegrind timeout
```

Options before the program name belong to `profile`; arguments after it are passed to the program. `--advanced` and `--timeout` are also supported. A timeout of `0` disables the limit. By default, Cachegrind is stopped after the perf sampling time plus 20 seconds; partial results are marked as incomplete. If perf sampling fails, no default timeout is set.

Each run saves a separate directory under `./profile/` containing:

| File | Contents |
| --- | --- |
| `summary.txt` | Profiling summary |
| `cycles-lines.txt` | Perf cycles samples per source line |
| `cache-perf-lines.txt`, `branch-perf-lines.txt` | Perf cache and branch samples per source line |
| `cache-lines.txt`, `branch-lines.txt` | Simulated Cachegrind events per source line |

Use `less profile/<run>/summary.txt` or `cat` to read a report. Source files must be available at their debug-information paths. If `./profile` is already a file, run from a different directory.

**The program runs three times** when perf is available: for perf sampling, perf counters and Cachegrind. Runs can have side effects. Redirected or piped stdin is saved and replayed for each run; interactive input must be entered again. Input from a pipe must end before profiling starts.

## Understanding the results

- Perf samples hardware events. Function and source-line shares are estimates filtered to the program binary, not exact event counts. Few samples make the estimates unreliable; sample locations may not be exactly where an event originated. Kernel and shared-library samples are excluded from these lists.
- Perf's total cache-miss count and branch miss rate cover the whole process in user mode, including libraries. Generic cache events depend on the CPU and do not necessarily describe a specific cache level. Hardware-counter permissions may need to be configured through `perf_event_paranoid`.
- Cachegrind attempts to detect the current CPU's cache configuration, but its results are **simulated**, not hardware measurements. It models L1 instruction and data caches and a last-level cache (LL), not separate L2 and L3 caches. LL miss rates are per original access.
- Cachegrind results are filtered using the binary's function names. This is approximate: missing or inlined symbols may be omitted, and library functions with matching names may be included. Optimization and debug information affect source-line mapping.
