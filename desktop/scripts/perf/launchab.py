#!/usr/bin/env python3
"""launchab.py <app> <profile> <rounds> <label=ENV=VAL,...> ... : interleaved launch runs of several variants; medians."""
import subprocess, sys, re, statistics, os, time
app, prof, rounds = sys.argv[1], sys.argv[2], int(sys.argv[3])
variants = []
for spec in sys.argv[4:]:
    label, _, envs = spec.partition('=')
    variants.append((label, [e for e in envs.split(';') if e]))
here = os.path.dirname(os.path.abspath(__file__))
data = {label: [] for label, _ in variants}
for r in range(rounds):
    for label, envs in variants:
        out = subprocess.run([sys.executable, os.path.join(here, 'tuff.py'), app, prof, '60', '-'] + envs, input='wait 4\nlaunchclock\nquit\n', capture_output=True, text=True).stdout
        m = re.search(r'launchclock (.*)', out)
        if m:
            d = dict((k, int(v)) for k, v in re.findall(r'(\w+)=(\d+)', m.group(1)))
            if 'firstFrame' in d and 'pageCommit' in d: data[label].append(d)
        time.sleep(1.2)
def med(rows, f):
    vals = [f(r) for r in rows]
    return statistics.median(vals) if vals else float('nan')
print('%-22s %3s | since main(): %-10s %-10s %-10s %-10s | AppKit gap | %s' % ('variant', 'n', 'didFinish', 'firstFrame', 'commit', 'finish', 'firstFrame runs'))
for label, _ in variants:
    rows = data[label]
    print('%-22s %3d |               %-10.0f %-10.0f %-10.0f %-10.0f | %s' % (label, len(rows),
        med(rows, lambda r: r['didFinish'] - r['main']), med(rows, lambda r: r['firstFrame'] - r['main']),
        med(rows, lambda r: r['pageCommit'] - r['main']), med(rows, lambda r: r.get('pageFinish', r['pageCommit']) - r['main']),
        '%4.0f      | ' % med(rows, lambda r: r['didFinish'] - r['restored']) + ' '.join(str(r['firstFrame'] - r['main']) for r in rows)))
