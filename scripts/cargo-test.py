#!/usr/bin/env python3
"""Runs the server's tests and says what failed.

Usage: python3 scripts/cargo-test.py [arguments for `cargo test`, default --workspace]

Runs `cargo test --no-fail-fast` in server/ and exits with its status. The whole log goes to
stdout. On GitHub Actions the failed tests and compiler errors also become annotations of the run,
because its log can only be read when signed in.
"""
import os
import re
import subprocess
import sys
from pathlib import Path

SERVER = Path(__file__).resolve().parent.parent / 'server'
# What GitHub keeps: ten error annotations per step, 4096 characters each.
LIMIT, LENGTH = 10, 4000


def failures(lines):
    """[(title, text)] of the failed tests (with their output), the compiler's errors and the test
    programs that ended by a signal or a crash."""
    found, failed, section, in_test = [], [], None, False
    for line in lines:
        test = re.match(r'---- (.+) stdout ----$', line)
        error = not in_test and re.match(r'error(?:\[E\d+\])?: (?!test failed|\d+ targets? failed)(.+)', line)
        crash = re.search(r"process didn't exit successfully: `(.+?)`? \((?!exit (?:status|code): 101\))(.+)\)", line)
        ended = re.match(r'test (.+) \.\.\. FAILED$', line)
        if ended:
            failed.append(ended[1])
        if test or error:
            section, in_test = [], bool(test)
            found.append(((test or error)[1], section))
        elif line == 'failures:' or line.startswith('test result:'):
            section, in_test = None, False
        if crash:
            found.append((f'{Path(crash[1].split()[0]).name}: {crash[2]}', [line.strip()]))
        elif section is not None and not test:
            section.append(line)
    found = [(title, '\n'.join(text).strip()) for title, text in found]
    named = {title for title, _ in found}
    return found + [(name, 'It printed nothing.') for name in failed if name not in named]


def annotation(title, text):
    def escape(value):
        return value.replace('%', '%25').replace('\r', '%0D').replace('\n', '%0A')
    title = escape(title[:200]).replace(':', '%3A').replace(',', '%2C')
    return f'::error title={title}::{escape(text[:LENGTH]) or "failed"}'


def main():
    command = ['cargo', 'test', '--no-fail-fast', *(sys.argv[1:] or ['--workspace'])]
    process = subprocess.Popen(command, cwd=SERVER, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               encoding='utf-8', errors='replace')
    lines = []
    for line in process.stdout:
        lines.append(re.sub(r'\x1b\[[0-9;]*m', '', line.rstrip('\r\n')))
        sys.stdout.write(line)
        sys.stdout.flush()
    status = process.wait()
    if status and os.environ.get('GITHUB_ACTIONS') == 'true':
        found = failures(lines) or [('cargo test', '\n'.join(lines[-40:]))]
        names = '\n'.join(title for title, _ in found)
        print(annotation(f'{len(found)} failed', names))
        for title, text in found[:LIMIT - 1]:
            print(annotation(title, text))
    return status


if __name__ == '__main__':
    if hasattr(sys.stdout, 'reconfigure'):
        sys.stdout.reconfigure(encoding='utf-8', errors='replace')
    sys.exit(main())
