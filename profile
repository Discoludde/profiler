#!/usr/bin/env python3
"""A small perf and Cachegrind frontend; see README.md."""
import argparse
import collections
import contextlib
import io
import os
import re
import signal
import shutil
import subprocess
import sys
import tempfile
import time

EVENTS = ('Ir', 'I1mr', 'ILmr', 'Dr', 'D1mr', 'DLmr', 'Dw', 'D1mw', 'DLmw', 'Bc', 'Bcm', 'Bi', 'Bim')
ZERO = lambda: collections.Counter()


def run(cmd, **kwargs):
    return subprocess.run(cmd, **kwargs)


def symbols(binary):
    p = run(['nm', '--defined-only', binary], text=True, capture_output=True)
    if p.returncode:
        sys.exit('Could not read program symbols with nm. Use a binary with symbols (-g).')
    return {parts[-1] for line in p.stdout.splitlines()
            if len(parts := line.split()) >= 3 and parts[-2] in ('t', 'T', 'w', 'W')}


def parse_cache(path, allowed):
    functions = collections.defaultdict(ZERO)
    lines = collections.defaultdict(ZERO)
    events, filename, function = [], '', ''
    # Cachegrind normally uses uncompressed names; handle compressed names too.
    names = {'fl': {}, 'fn': {}}
    with open(path, encoding='utf-8', errors='replace') as f:
        for raw in f:
            line = raw.strip()
            if line.startswith('events:'):
                events = line.split()[1:]
            elif line.startswith(('fl=', 'fn=')):
                kind, value = line.split('=', 1)
                match = re.match(r'^\((\d+)\)(?:\s+(.*))?$', value)
                if match:
                    ident, text = match.groups()
                    if text is not None:
                        names[kind][ident] = text
                    value = names[kind].get(ident, '')
                if kind == 'fl':
                    filename = value
                else:
                    function = value
            elif line and line[0].isdigit() and function in allowed:
                fields = line.split()
                if len(fields) != len(events) + 1:
                    continue
                try:
                    lineno = int(fields[0])
                    counts = collections.Counter(dict(zip(events, map(int, fields[1:]))))
                except ValueError:
                    continue
                functions[(function, filename)].update(counts)
                lines[(function, filename, lineno)].update(counts)
    return functions, lines


def metric(counts, category):
    if category == 'cache':
        return counts['I1mr'] + counts['D1mr'] + counts['D1mw']
    return counts['Bcm'] + counts['Bim']


def rate(n, d):
    return f'{100*n/d:.2f} %' if d else '– (no accesses)'


def show_table(functions, category):
    total = sum(metric(c, category) for c in functions.values())
    for (fn, file), counts in sorted(functions.items(), key=lambda x: metric(x[1], category), reverse=True)[:15]:
        value = metric(counts, category)
        if value:
            print(f'  {100*value/total:6.2f}%  {value:12,d}  {fn}  ({os.path.basename(file)})')
    if not total:
        print('  No matches in the program symbols.')


def read_samples(perf_file, binary):
    p = run(['perf', 'script', '-i', perf_file, '-F', 'event,period,ip,sym,dso,srcline'],
            text=True, capture_output=True, env={**os.environ, 'LC_ALL': 'C'})
    result = collections.defaultdict(lambda: collections.defaultdict(ZERO))
    sample_lines = collections.defaultdict(lambda: collections.defaultdict(ZERO))
    if p.returncode:
        return result, sample_lines
    pattern = re.compile(r'^\s*(\d+)\s+(cycles|cache-misses|branch-misses):u:\s+\S+\s+(.+?)\s+\((.+)\)\s*$')
    pending = None
    for line in p.stdout.splitlines():
        match = pattern.match(line)
        if not match:
            location = re.match(r'^\s+(.+):(\d+)\s*$', line)
            if pending and location:
                event, symbol, period = pending
                file, lineno = location.groups()
                sample_lines[event][(symbol, file, int(lineno))]['period'] += period
                sample_lines[event][(symbol, file, int(lineno))]['samples'] += 1
            pending = None
            continue
        pending = None
        period, event, symbol, dso = match.groups()
        if os.path.realpath(dso) != os.path.realpath(binary):
            continue
        if symbol in ('[unknown]', '??'):
            continue
        result[event][symbol]['period'] += int(period)
        result[event][symbol]['samples'] += 1
        pending = (event, symbol, int(period))
    return result, sample_lines


def annotate_perf(event, sample_lines, samples, lines, available):
    name = {'cycles': 'cycles', 'cache-misses': 'cache misses',
            'branch-misses': 'branch mispredictions'}[event]
    print(f'Perf {name} sampling: estimated share of matched program events per source line.')
    print('Samples are statistical estimates, not exact event counts.')
    if event not in available:
        print(f'Perf {name} sampling is unavailable.')
        return
    entries = samples.get(event, {})
    total = sum(item['period'] for item in entries.values())
    count = sum(item['samples'] for item in entries.values())
    if count < 100:
        print('WARNING: Fewer than 100 samples; use a larger input or longer workload.')
    event_lines = sample_lines.get(event, {})
    if not event_lines or not total:
        print('No samples could be mapped to source lines. Compile with -g and run a longer workload.')
        return
    mapped = sum(item['period'] for item in event_lines.values())
    print(f'Mapped to source lines: {100 * mapped / total:.2f}% of sampled events.')
    paths = collections.defaultdict(set)
    for _, path, _ in lines:
        paths[os.path.basename(path)].add(path)
    sources = {}
    for (fn, file, lineno), item in sorted(event_lines.items(), key=lambda entry: (entry[0][1], entry[0][2], entry[0][0])):
        candidates = paths.get(os.path.basename(file), set())
        path = file if os.path.isfile(file) else next(iter(candidates)) if len(candidates) == 1 else ''
        if path not in sources:
            try:
                with open(path, encoding='utf-8', errors='replace') as source:
                    sources[path] = source.readlines()
            except OSError:
                sources[path] = []
        source = sources[path]
        text = source[lineno - 1].rstrip() if 0 < lineno <= len(source) else '[source unavailable]'
        print(f'{os.path.basename(file)}:{lineno:<6} {100 * item["period"] / total:8.2f}%  {fn}: {text}')


def read_stats(path):
    values = {}
    try:
        with open(path, encoding='utf-8') as f:
            for line in f:
                fields = line.strip().split(';')
                if len(fields) >= 3:
                    try:
                        values[fields[2]] = int(fields[0])
                    except ValueError:
                        pass
    except OSError:
        pass
    return values


def show_sample_table(samples, event, available):
    if event not in available:
        print('  Unavailable: the perf event is unsupported or access is denied.')
        return
    entries = samples.get(event, {})
    count = sum(item['samples'] for item in entries.values())
    period = sum(item['period'] for item in entries.values())
    print(f'  Samples in program functions: {count}')
    if count < 100:
        print('  WARNING: Fewer than 100 samples; results may be unreliable.')
        print('  Use a larger input or a longer-running workload.')
    if not period:
        print('  No samples matched the program functions.')
        return
    print('  Share*    Samples  Function')
    for name, item in sorted(entries.items(), key=lambda x: x[1]['period'], reverse=True)[:10]:
        print(f"  {100*item['period']/period:6.1f} %  {item['samples']:7,d}  {name}")
    print('  * Estimated share of events in matched program functions.')


def show_summary(functions, samples, stats, available, cache_timed_out=False, cache_available=True, cache_timeout=None):
    print('\n' + '━' * 58)
    print('  PROFILING RESULTS')
    print('━' * 58)
    print('\n  CYCLES  ·  perf / measured')
    print('  ' + '─' * 54)
    show_sample_table(samples, 'cycles', available)
    print('\n  CACHE  ·  perf / measured')
    print('  ' + '─' * 54)
    misses = stats.get('cache-misses:u')
    if misses is not None:
        print(f'  Generic cache misses: {misses:,} (CPU-dependent event)')
        print('  Whole process in user mode, including libraries.')
    else:
        print('  The perf cache miss counter is unavailable.')
    show_sample_table(samples, 'cache-misses', available)
    print('\n  BRANCH PREDICTION  ·  perf / measured')
    print('  ' + '─' * 54)
    branches, misses = stats.get('branches:u'), stats.get('branch-misses:u')
    if branches is not None and misses is not None:
        print(f'  Mispredictions: {misses:,} / {branches:,} branches  ({rate(misses, branches)})')
        print('  Whole process in user mode, including libraries.')
    else:
        print('  Perf miss rate unavailable.')
    show_sample_table(samples, 'branch-misses', available)
    total = ZERO()
    for counts in functions.values():
        total.update(counts)
    print('\n  CACHEGRIND  ·  simulated, matched program functions only')
    print('  ' + '─' * 54)
    print('  Cachegrind attempts to detect the current CPU cache configuration.')
    if cache_timed_out:
        print(f'  WARNING: Cachegrind exceeded the {cache_timeout:.1f}-second time limit.')
        print('  Use a smaller input for Cachegrind.')
        if cache_available:
            print('  The simulated results below are incomplete.')
    if not cache_available:
        print('  No Cachegrind data is available.')
        return
    print('  L1 instruction: {:>12}   L1 data: {:>12}'.format(
        rate(total['I1mr'], total['Ir']), rate(total['D1mr'] + total['D1mw'], total['Dr'] + total['Dw'])))
    print('  LL instruction: {:>12}   LL data: {:>12}'.format(
        rate(total['ILmr'], total['Ir']), rate(total['DLmr'] + total['DLmw'], total['Dr'] + total['Dw'])))
    print('  Cachegrind simulates L1 and last-level cache (LL), not separate L2/L3.')
    print('  Source annotation with simulated values is available in advanced mode.')

def annotate(lines, category):
    grouped = collections.defaultdict(list)
    for (fn, file, lineno), counts in lines.items():
        value = metric(counts, category)
        if value:
            grouped[file].append((lineno, fn, value))
    total = sum(value for entries in grouped.values() for _, _, value in entries)
    if not grouped:
        print('No source lines with events found.')
    else:
        print('Share of simulated events across all matched program functions:')
    for file, entries in sorted(grouped.items()):
        print(f'\n--- {os.path.basename(file)} ---')
        try:
            with open(file, encoding='utf-8', errors='replace') as f:
                source = f.readlines()
        except OSError:
            source = []
        for lineno, fn, value in sorted(entries):
            text = source[lineno-1].rstrip() if 0 < lineno <= len(source) else '[source unavailable]'
            print(f'{lineno:6} {100 * value / total:9.2f}%  {fn}: {text}')


def main():
    parser = argparse.ArgumentParser(description='Profile a program with perf and Cachegrind.')
    parser.add_argument('-a', '--advanced', action='store_true', help='also print source annotations')
    parser.add_argument('-t', '--timeout', type=float, default=None, metavar='SECONDS',
                        help='Cachegrind time limit in seconds; omit value or use 0 to disable')
    parser.add_argument('program', help='executable program file')
    parser.add_argument('args', nargs=argparse.REMAINDER, help='arguments passed to the program')
    argv = sys.argv[1:]
    # A bare -t must not consume the following program path.
    for index, value in enumerate(argv):
        if value in ('-t', '--timeout'):
            try:
                float(argv[index + 1])
            except (IndexError, ValueError):
                argv.insert(index + 1, '0')
            break
        if not value.startswith('-'):
            break
    args = parser.parse_args(argv)
    if args.timeout is not None and (not 0 <= args.timeout < float('inf')):
        parser.error('timeout must be a non-negative finite number of seconds')
    for tool in ('valgrind', 'nm'):
        if not shutil.which(tool):
            parser.error(f'{tool} must be installed')
    binary = os.path.abspath(args.program)
    if not os.path.isfile(binary) or not os.access(binary, os.X_OK):
        parser.error('the program must be an executable file')
    allowed = symbols(binary)
    if not allowed:
        parser.error('the program has no function symbols; compile with -g and do not strip')
    output_dir = os.path.abspath('profile')
    if os.path.exists(output_dir) and not os.path.isdir(output_dir):
        parser.error(f'cannot create output directory: {output_dir} is not a directory')
    try:
        os.makedirs(output_dir, exist_ok=True)
        report_dir = tempfile.mkdtemp(prefix=time.strftime('%Y%m%d-%H%M%S-'), dir=output_dir)
    except OSError as exc:
        parser.error(f'cannot create output directory: {exc}')
    command = [binary] + args.args
    with tempfile.TemporaryDirectory(prefix='profile-') as tmp:
        cache = os.path.join(tmp, 'cachegrind.out')
        perfdata = os.path.join(tmp, 'perf.data')
        statdata = os.path.join(tmp, 'perf.stat')
        input_path = None
        if not sys.stdin.isatty():
            input_path = os.path.join(tmp, 'stdin')
            with open(input_path, 'wb') as saved:
                shutil.copyfileobj(sys.stdin.buffer, saved)

        def run_program(cmd, timeout=None):
            if input_path:
                with open(input_path, 'rb') as saved:
                    return run_timed(cmd, saved, timeout)
            return run_timed(cmd, None, timeout)

        def run_timed(cmd, stdin, timeout):
            if timeout is None:
                return run(cmd, stdin=stdin)
            process = subprocess.Popen(cmd, stdin=stdin, start_new_session=True)
            try:
                process.wait(timeout=timeout)
                return subprocess.CompletedProcess(cmd, process.returncode), False
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(process.pid, signal.SIGINT)
                except ProcessLookupError:
                    pass
                try:
                    process.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    try:
                        os.killpg(process.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    process.wait()
                return subprocess.CompletedProcess(cmd, process.returncode), True

        available = []
        if shutil.which('perf'):
            for event in ('cycles', 'cache-misses', 'branch-misses'):
                probe = run(['perf', 'record', '-q', '-e', event + ':u', '-o',
                             os.path.join(tmp, 'probe.data'), '--', 'true'],
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                if probe.returncode == 0:
                    available.append(event)
        perf_ok = bool(available)
        perf_runtime = None
        stats = {}
        if perf_ok:
            print('Running perf sampling, perf counters and Cachegrind (three program runs).', file=sys.stderr, flush=True)
            if not input_path:
                print('Interactive input must be entered again for each run.', file=sys.stderr)
            events = ','.join(event + ':u' for event in available)
            start = time.monotonic()
            result = run_program(['perf', 'record', '-q', '-F', '9999', '-e', events, '-o', perfdata, '--'] + command)
            perf_runtime = time.monotonic() - start
            if result.returncode:
                print('Warning: perf recording failed; samples will not be shown.', file=sys.stderr)
                perf_ok = False
                available = []
                perf_runtime = None
            print('Running perf counters...', file=sys.stderr, flush=True)
            result = run_program(['perf', 'stat', '-x', ';', '-o', statdata, '-e',
                                  'cache-references:u,cache-misses:u,branches:u,branch-misses:u', '--'] + command)
            stats = read_stats(statdata)
            if result.returncode:
                print(f'Warning: perf stat or the program exited with status {result.returncode}.', file=sys.stderr)
        else:
            print('Warning: perf is missing or hardware counters are not permitted.', file=sys.stderr)
        print('Running Cachegrind...', file=sys.stderr, flush=True)
        cache_cmd = ['valgrind', '--tool=cachegrind', '--branch-sim=yes', '--cachegrind-out-file=' + cache, '--quiet'] + command
        cache_timeout = (None if args.timeout == 0 else args.timeout) if args.timeout is not None else (
            perf_runtime + 20 if perf_runtime is not None else None)
        if cache_timeout is not None:
            result, cache_timed_out = run_program(cache_cmd, timeout=cache_timeout)
        else:
            if args.timeout is None:
                print('Warning: no perf runtime available; Cachegrind has no time limit.', file=sys.stderr)
            else:
                print('Cachegrind timeout disabled.', file=sys.stderr)
            result = run_program(cache_cmd)
            cache_timed_out = False
        cache_available = os.path.isfile(cache)
        if not cache_available and not cache_timed_out:
            sys.exit('Cachegrind produced no data; check the program and Valgrind.')
        if result.returncode and not cache_timed_out:
            print(f'Warning: the program under Cachegrind exited with status {result.returncode}.', file=sys.stderr)
        functions, lines = parse_cache(cache, allowed) if cache_available else ({}, {})
        samples, sample_lines = read_samples(perfdata, binary) if perf_ok else ({}, {})
        def capture(func, *values):
            output = io.StringIO()
            with contextlib.redirect_stdout(output):
                func(*values)
            return output.getvalue()

        summary = capture(show_summary, functions, samples, stats, available, cache_timed_out, cache_available, cache_timeout)
        annotations = {}
        for category in ('cache', 'branch'):
            warning = ('WARNING: Cachegrind timed out; these results are incomplete.\n'
                       if cache_timed_out else '')
            annotations[category] = warning + capture(annotate, lines, category)
        for event in ('cycles', 'cache-misses', 'branch-misses'):
            annotations[event] = capture(annotate_perf, event, sample_lines, samples, lines, available)
        for filename, contents in [('summary.txt', summary),
                                   ('cycles-lines.txt', annotations['cycles']),
                                   ('cache-lines.txt', annotations['cache']),
                                   ('branch-lines.txt', annotations['branch']),
                                   ('cache-perf-lines.txt', annotations['cache-misses']),
                                   ('branch-perf-lines.txt', annotations['branch-misses'])]:
            with open(os.path.join(report_dir, filename), 'w', encoding='utf-8') as report:
                report.write(contents)
        print(summary, end='')
        print(f'\nReports saved in {report_dir}')
        if args.advanced:
            for category in ('cycles', 'cache-misses', 'cache', 'branch-misses', 'branch'):
                source = 'Cachegrind, simulated' if category in ('cache', 'branch') else 'perf, sampled'
                print(f'\n=== {category.replace("-", " ").title()} lines ({source}) ===')
                print(annotations[category], end='')


if __name__ == '__main__':
    try:
        main()
    except KeyboardInterrupt:
        sys.exit('\nInterrupted.')
