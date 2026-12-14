"""Alternate checked warm registry calls on one Linux CPU. Emit one CSV row per batch."""
import csv
import os
from pathlib import Path
import subprocess
import sys


def measure(binary, label, count, floor):
    command = ['/usr/bin/time', '-f', '%M', binary, label, str(count)]
    if floor:
        command.append('floor')
    result = subprocess.run(command, capture_output=True, text=True, timeout=30, check=True)
    name, wall, cpu = result.stdout.split()
    if name != label or min(int(wall), int(cpu)) <= 0:
        raise ValueError(result.stdout)
    return int(wall), int(cpu), int(result.stderr), binary.stat().st_size


baseline, candidate, psh = (Path(arg).resolve(strict=True) for arg in sys.argv[1:])
core, = os.sched_getaffinity(0)
subjects = [('baseline', baseline), ('candidate', candidate), ('psh', psh), ('floor', candidate)]
out = csv.writer(sys.stdout, lineterminator='\n')
out.writerow(['cpu', 'round', 'name', 'subject', 'calls', 'wall_ns', 'cpu_ns', 'rss_kib', 'bytes'])
for turn in range(20):
    for label in ['cat', 'head', 'tail', 'wc', 'grep', 'uniq', 'sort']:
        for subject, binary in subjects[::1 if turn % 2 == 0 else -1]:
            floor = subject == 'floor'
            count = 100000 if floor else 500
            out.writerow([core, turn, label, subject, count, *measure(binary, label, count, floor)])
