"""Reproduce the Mac Under Load experiment with local MLX weights. No downloads."""
import argparse
import os
from pathlib import Path
import signal
import subprocess as sp
import sys
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
COMPILE = ['/bin/sh', '-ec', 'for i in 1 2 3; do /usr/bin/xcrun swiftc -O -c Sources/PurrCoreCore/Models.swift -o /dev/null; done']
PROMPT = ('Write a Swift function for each positive integer, starting at 1. Continue for 1000 functions.\n'
          'func value1() -> Int { 1 }\n')
ORDER = 'ABBA' * 3


def coverage(ticks, start, end):
    """Reject liveness alone, stale bursts, mid-run stalls and early stops."""
    inside = [t for t in ticks if start <= t <= end]
    if not (ticks and ticks[0] < start < end < ticks[-1] and len(inside) >= 10):
        raise ValueError('Insufficient token coverage')
    gaps = [b - a for a, b in zip([start] + inside, inside + [end])]
    if max(gaps) > 0.5 or min(gaps) < 0:
        raise ValueError('Token gap or invalid clock order')
    return len(inside), max(gaps)


def pressure():
    level = sp.check_output(['/usr/sbin/sysctl', '-n', 'kern.memorystatus_vm_pressure_level'],
                            timeout=5).strip()
    if level not in (b'1', b'2'):
        raise RuntimeError('Critical or unknown memory pressure; stopped')
    return 'normal' if level == b'1' else 'warning'


def expect(proc, prefix):
    for line in proc.stderr:
        if line.startswith(prefix):
            return time.monotonic()
    raise RuntimeError('CLI did not finish the specified step')


def series(binary, prepare, card_path=None):
    rows = []
    levels = []
    args = [binary, 'under-load', '--pairs', '6']
    if prepare is not None and card_path is not None:
        args += ['--png', str(card_path)]
    proc = sp.Popen(args + ['--'] + COMPILE, cwd=ROOT,
                    stdin=sp.PIPE, stdout=sp.PIPE, stderr=sp.PIPE, text=True)
    try:
        for index, mode in enumerate(ORDER, 1):
            expect(proc, 'Ready ' + mode + '?')
            if index % 2:
                if prepare:
                    if pressure() != 'normal':
                        raise RuntimeError('Not enough headroom to start a new pair')
                    generate = prepare()
                    time.sleep(2)
                else:
                    generate = None
            levels.append(pressure())
            if levels[-1] == 'warning':
                for _ in range(15):
                    time.sleep(2)
                    if pressure() == 'normal':
                        break
                else:
                    raise RuntimeError('Sustained pressure; stopped')
            times = []
            active = generate is not None and mode == 'B'
            if active:
                tokens = generate()
                for _ in range(32):
                    next(tokens)
                    times.append(time.monotonic())
            start = time.monotonic()
            proc.stdin.write(mode + '\n')
            proc.stdin.flush()
            if active:
                # The reader marks completion independently of token production.
                finished = []
                def observe():
                    finished.append(expect(proc, 'Finished B.'))
                reader = threading.Thread(target=observe, daemon=True)
                reader.start()
                for _ in tokens:
                    times.append(time.monotonic())
                    if finished and times[-1] > finished[0]:
                        break
                tokens.close()
                import mlx.core as mx
                mx.synchronize()
                mx.clear_cache()
                reader.join(timeout=10)
                if not finished:
                    raise RuntimeError('No finish boundary')
                end = finished[0]
                count, gap = coverage(times, start, end)
                rows.append(f'| {index} | {end-start:.3f} | {count} | {31/(times[31]-times[0]):.1f} | '
                            f'{count/(end-start):.1f} | {gap:.3f} |')
            else:
                expect(proc, 'Finished ' + mode + '.')
            print("experiment" if generate else "control", index, mode, 'ok', file=sys.stderr, flush=True)
            if prepare and index % 2 == 0:
                import gc
                import mlx.core as mx
                generate = None
                gc.collect()
                mx.synchronize()
                mx.clear_cache()
            time.sleep(3)
        report = proc.stdout.read()
        if proc.wait(timeout=5) or report.count(' | A | ') != 6 or report.count(' | B | ') != 6:
            raise RuntimeError('Incomplete series')
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=4)
            except sp.TimeoutExpired:
                proc.kill()
                proc.wait()
        for pipe in (proc.stdin, proc.stdout, proc.stderr):
            pipe.close()
    report += '\nPressure at readiness (wait for normal on warning): ' + ', '.join(levels) + '.\n'
    if rows:
        report += ('\n### Token deliveries during the observer window\n\n| Run | Window (s) | Tokens | Pre-roll (tok/s) | Observed (tok/s) | Max gap (s) |\n'
                   '|---:|---:|---:|---:|---:|---:|\n' + '\n'.join(rows) + '\n')
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('model', nargs='?', type=Path, help='Trusted local MLX model directory')
    parser.add_argument('--control', action='store_true', help='No model in either arm; no MLX required')
    parser.add_argument('--png', type=Path, help='New PNG for the active comparison')
    args = parser.parse_args()
    card = args.png.absolute() if args.png else None
    if card and (card.suffix.lower() != '.png' or card.exists() or card.is_symlink() or not card.parent.is_dir()):
        parser.error('Choose an unused .png in an existing directory')
    if args.control:
        if card or args.model:
            parser.error('Control takes no model or PNG')
    else:
        if not args.model or not (args.model / 'config.json').is_file():
            parser.error('Expected a local MLX model directory')
        model_dir = args.model.resolve(strict=True)
    binary = ROOT / '.build/release/purrcorectl'
    if not binary.is_file():
        parser.error('Build the release purrcorectl first')
    if pressure() != 'normal':
        raise RuntimeError('Start only at normal pressure')
    if args.control:
        sp.run(COMPILE, cwd=ROOT, timeout=60, check=True)
        control = series(binary, None)
        print('# Control · no model loaded by this script in either arm\n\n' + control)
        return
    os.environ.update(HF_HUB_OFFLINE='1', TRANSFORMERS_OFFLINE='1', HF_HUB_DISABLE_TELEMETRY='1')
    import mlx.core as mx
    from mlx_lm import load
    from mlx_lm.generate import generate_step
    mx.set_cache_limit(64 * 1024 * 1024)
    # Retain the same model for a full pair, then release it during the rest.
    def prepare():
        model, tokenizer = load(str(model_dir), tokenizer_config={'trust_remote_code': False}, trust_remote_code=False)
        prompt = mx.array(tokenizer.encode(PROMPT))
        for _ in generate_step(prompt, model, max_tokens=32):
            pass
        mx.synchronize()
        mx.clear_cache()
        return lambda: generate_step(prompt, model, max_tokens=1024)

    sp.run(COMPILE, cwd=ROOT, timeout=60, check=True)
    comparison = series(binary, prepare, card)
    print('# Comparison · A idle, B generating\n\n' + comparison)


if __name__ == '__main__':
    def timed_out(*_):
        raise TimeoutError('Experiment exceeded ten minutes')
    signal.signal(signal.SIGALRM, timed_out)
    signal.alarm(600)
    main()
