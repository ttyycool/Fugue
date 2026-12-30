#!/usr/bin/env python3
"""Runs the server's tests and says what failed.

Usage: python3 scripts/cargo-test.py [arguments for `cargo test`, default --workspace]

Runs `cargo test --no-fail-fast` in server/ and exits with its status. The whole log goes to
stdout. On GitHub Actions the failed tests and compiler errors also become annotations of the run,
because its log can only be read when signed in. A test program that prints nothing for ten minutes
there is ended, with the tests that hang named, and the next one runs; after the third the run ends.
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
# Seconds without output after which a run on GitHub Actions counts as hanging, and how often.
SILENCE, HANGS = 600, 3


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


def shared(found, room):
    """`found` in at most `room` annotations: several tests share one when there are more."""
    size = -(-len(found) // room) or 1
    for at in range(0, len(found), size):
        group = found[at:at + size]
        if size == 1:
            yield group[0]
        else:
            part = LENGTH // size - 1
            yield f'{len(group)} tests', '\n'.join(f'== {title}\n{text}'[:part] for title, text in group)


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


def end_test(lines):
    """Ends the test program that runs, so that cargo goes on with the next. False: none runs."""
    started = [m[1] for line in lines if (m := re.match(r'\s*Running .*\((.+)\)$', line))]
    if not started:
        return False
    name = re.split(r'[\\/]', started[-1])[-1]
    command = ['taskkill', '/T', '/F', '/IM', name] if os.name == 'nt' else ['pkill', '-KILL', '-f', name]
    return subprocess.run(command, check=False).returncode == 0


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

    lines, hung, program = [], [], 0
    while True:
        try:
            line = output.get(timeout=SILENCE if on_github else None)
        except queue.Empty:
            if process.poll() is not None:
                break  # Cargo ended; something a test left behind still holds its output open.
            hung.append('\n'.join(hanging(lines[program:]) or lines[-20:]))
            if len(hung) < HANGS and end_test(lines[program:]):
                continue
            end(process)
            break
        if line is None:
            break
        lines.append(re.sub(r'\x1b\[[0-9;]*m', '', line.rstrip('\r\n')))
        if re.match(r'\s*Running ', lines[-1]):
            program = len(lines) - 1
        sys.stdout.write(line)
        sys.stdout.flush()
    status = process.wait()
    if on_github and (status or hung):
        ended = [(f'No output for {SILENCE // 60} minutes, ended', f'Still running:\n{names}') for names in hung]
        found = ended + failures(lines)
        found = found or [('cargo test', '\n'.join(lines[-40:]))]
        print(annotation(f'{len(found)} failed', '\n'.join(title for title, _ in found)))
        for title, text in shared(found, LIMIT - 1):
            print(annotation(title, text))
    return status or (1 if hung else 0)


if __name__ == '__main__':
    if hasattr(sys.stdout, 'reconfigure'):
        sys.stdout.reconfigure(encoding='utf-8', errors='replace')
    sys.exit(main())
