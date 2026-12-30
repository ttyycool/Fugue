#!/usr/bin/env python3
"""Runs the server's tests and says what failed.

Usage: python3 scripts/cargo-test.py [arguments for `cargo test`, default --workspace]

Runs `cargo test --no-fail-fast` in server/ and exits with its status. The whole log goes to
stdout. On GitHub Actions the failed tests and compiler errors also become annotations of the run,
because its log can only be read when signed in, and a run that prints nothing for ten minutes is
ended, with the tests that hang named.
"""
import os
import queue
import re
import signal
import subprocess
import sys
import threading
from pathlib import Path

SERVER = Path(__file__).resolve().parent.parent / 'server'
# What GitHub keeps: ten error annotations per step, 4096 characters each.
LIMIT, LENGTH = 10, 4000
# Seconds without output after which a run on GitHub Actions counts as hanging.
SILENCE = 600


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
    return found + [(name, 'Its output was not printed.') for name in failed if name not in named]


def annotation(title, text):
    def escape(value):
        return value.replace('%', '%25').replace('\r', '%0D').replace('\n', '%0A')
    title = escape(title[:200]).replace(':', '%3A').replace(',', '%2C')
    return f'::error title={title}::{escape(text[:LENGTH]) or "failed"}'


def hanging(lines):
    """The tests the test program said take long and that did not end."""
    slow = [m[1] for line in lines if (m := re.match(r'test (.+) has been running for over', line))]
    ended = {m[1] for line in lines if (m := re.match(r'test (.+) \.\.\. ', line))}
    return [name for name in dict.fromkeys(slow) if name not in ended]


def end(process):
    """Ends cargo and the test programs it started."""
    if os.name == 'nt':
        subprocess.run(['taskkill', '/T', '/F', '/PID', str(process.pid)], check=False)
    else:
        os.killpg(process.pid, signal.SIGKILL)


def main():
    on_github = os.environ.get('GITHUB_ACTIONS') == 'true'
    command = ['cargo', 'test', '--no-fail-fast', *(sys.argv[1:] or ['--workspace'])]
    # On GitHub a group of its own, so that all of it can be ended; elsewhere Ctrl-C reaches it.
    process = subprocess.Popen(command, cwd=SERVER, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               encoding='utf-8', errors='replace', start_new_session=on_github)
    output = queue.Queue()

    def read():
        for line in process.stdout:
            output.put(line)
        output.put(None)
    threading.Thread(target=read, daemon=True).start()

    lines, hung = [], None
    while True:
        try:
            line = output.get(timeout=SILENCE if on_github else None)
        except queue.Empty:
            hung = hanging(lines)
            end(process)
            break
        if line is None:
            break
        lines.append(re.sub(r'\x1b\[[0-9;]*m', '', line.rstrip('\r\n')))
        sys.stdout.write(line)
        sys.stdout.flush()
    status = process.wait()
    if on_github and (status or hung is not None):
        found = failures(lines)
        if hung is not None:
            found.insert(0, (f'No output for {SILENCE // 60} minutes, ended', 'Still running:\n' + '\n'.join(hung or lines[-20:])))
        found = found or [('cargo test', '\n'.join(lines[-40:]))]
        print(annotation(f'{len(found)} failed', '\n'.join(title for title, _ in found)))
        for title, text in found[:LIMIT - 1]:
            print(annotation(title, text))
    return status or (1 if hung is not None else 0)


if __name__ == '__main__':
    if hasattr(sys.stdout, 'reconfigure'):
        sys.stdout.reconfigure(encoding='utf-8', errors='replace')
    sys.exit(main())
