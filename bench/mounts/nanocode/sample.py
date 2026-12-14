"""Collect checked release runs in fresh working directories, alternating the order."""
import csv
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path('target/release/examples').resolve()
columns = ['phase', 'wall_ns', 'cpu_ns', 'rss_bytes', 'journal_bytes', 'conflicts']
output = csv.writer(sys.stdout, lineterminator='\n')
output.writerow(['trial', 'owners', 'worker', 'size_bytes', *columns])
for trial in range(20):
    for owners in (1, 10, 50):
        order = ('direct', 'mounted') if trial % 2 == 0 else ('mounted', 'direct')
        for worker in order:
            exe = root / worker
            with tempfile.TemporaryDirectory(dir='target') as work:
                lines = subprocess.check_output(
                    [exe, str(owners)], cwd=work, text=True, timeout=120
                ).splitlines()
                phases = ('cold', 'warm', 'read', 'resume', 'stale')
                for line, phase in zip(lines, phases, strict=True):
                    fields = line.split(',')
                    if len(fields) != len(columns) or fields[0] != phase:
                        raise ValueError(line)
                    output.writerow([trial, owners, worker, exe.stat().st_size, *fields])
                sys.stdout.flush()
