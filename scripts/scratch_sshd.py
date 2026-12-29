"""A scratch sshd for the harnesses' ssh remote hosts: never the user's hosts, keys or agent.

- /usr/sbin/sshd as this user (no root), on 127.0.0.1 and a free port, with its own host key,
  authorized key and PID file in a scratch folder; StrictModes and PAM off.
- Every login runs `login.sh` (ForceCommand): HOME is a scratch home whose
  `~/.local/state/fugue/server.sock` the harness points at a scratch fugue-server, and whose `id -u`
  never names this user's real `/tmp/fugue-<uid>`.
- `config` is the client side, for `FUGUE_SSH_CONFIG` (honoured by Debug builds of the app and
  the server only): the scratch key, no agent, a scratch known-hosts file.

`stop()` ends the sshd and every process naming the folder (the app's ControlMasters live in
`<folder>/app-ssh`), then removes it.
"""
import os, shutil, signal, socket, subprocess, tempfile, time
from pathlib import Path


def _free_port():
    with socket.socket() as s:
        s.bind(('127.0.0.1', 0))
        return s.getsockname()[1]


def processes_naming(needle):
    out = subprocess.run(['ps', '-ax', '-o', 'pid=,command='], capture_output=True, text=True).stdout
    found = []
    for line in out.splitlines():
        pid, _, command = line.strip().partition(' ')
        if needle in command and pid.isdigit() and int(pid) != os.getpid():
            found.append(int(pid))
    return found


class ScratchSshd:
    def __init__(self):
        self.dir = Path(tempfile.mkdtemp(prefix='fgsd-', dir='/tmp'))
        self.user = subprocess.run(['/usr/bin/id', '-un'], capture_output=True, text=True).stdout.strip()
        for name in ('host_key', 'client_key'):
            subprocess.run(['/usr/bin/ssh-keygen', '-q', '-t', 'ed25519', '-N', '', '-C', 'fugue-scratch', '-f', str(self.dir / name)],
                           check=True, stdin=subprocess.DEVNULL)
        shutil.copy(self.dir / 'client_key.pub', self.dir / 'authorized_keys')
        self.home = self.dir / 'home'
        (self.home / '.local/bin').mkdir(parents=True)
        (self.home / '.local/state/fugue').mkdir(parents=True)
        self._script(self.home / '.local/bin/id', '#!/bin/sh\nif [ "$1" = -u ]; then echo scratch-none; else exec /usr/bin/id "$@"; fi\n')
        self._script(self.dir / 'login.sh', f'#!/bin/sh\nexport HOME="{self.home}"\nunset XDG_RUNTIME_DIR\n'
                     'export PATH="$HOME/.local/bin:/usr/bin:/bin"\nexec /bin/sh -c "$SSH_ORIGINAL_COMMAND"\n')
        self.port = _free_port()
        d = self.dir
        config = (f'Port {self.port}\nListenAddress 127.0.0.1\nHostKey {d}/host_key\nAuthorizedKeysFile {d}/authorized_keys\n'
                  f'PidFile {d}/sshd.pid\nStrictModes no\nUsePAM no\nPasswordAuthentication no\nKbdInteractiveAuthentication no\n'
                  f'PubkeyAuthentication yes\nAllowStreamLocalForwarding yes\nForceCommand {d}/login.sh\n')
        (d / 'sshd_config').write_text(config + 'PerSourcePenalties no\n')
        if subprocess.run(['/usr/sbin/sshd', '-t', '-f', str(d / 'sshd_config')], capture_output=True).returncode != 0:
            (d / 'sshd_config').write_text(config)
        self.config = d / 'ssh_config'
        self.config.write_text(f'Host *\n  IdentityFile {d}/client_key\n  IdentitiesOnly yes\n  IdentityAgent none\n'
                               f'  UserKnownHostsFile {d}/known_hosts\n  GlobalKnownHostsFile /dev/null\n'
                               '  StrictHostKeyChecking accept-new\n  PasswordAuthentication no\n  KbdInteractiveAuthentication no\n')
        log = open(d / 'sshd.log', 'w')
        self.process = subprocess.Popen(['/usr/sbin/sshd', '-D', '-e', '-f', str(d / 'sshd_config')], stdin=subprocess.DEVNULL,
                                        stdout=subprocess.DEVNULL, stderr=log, start_new_session=True)
        log.close()
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            try:
                socket.create_connection(('127.0.0.1', self.port), timeout=0.2).close()
                break
            except OSError:
                time.sleep(0.05)
        else:
            self.stop()
            raise RuntimeError('the scratch sshd did not start')

    @staticmethod
    def _script(path, body):
        path.write_text(body)
        path.chmod(0o755)

    def address(self, port=None):
        return f'ssh://{self.user}@127.0.0.1:{port or self.port}'

    def serve(self, server_socket):
        """Logins find `server_socket` where the app's probe looks first."""
        link = self.home / '.local/state/fugue/server.sock'
        if link.exists() or link.is_symlink(): link.unlink()
        link.symlink_to(server_socket)

    def stop(self):
        for sig in (signal.SIGTERM, signal.SIGKILL):
            pids = processes_naming(str(self.dir))
            if self.process and self.process.poll() is None: pids.append(self.process.pid)
            if not pids: break
            for pid in pids:
                try: os.kill(pid, sig)
                except OSError: pass
            deadline = time.monotonic() + 2
            while time.monotonic() < deadline and (processes_naming(str(self.dir)) or (self.process and self.process.poll() is None)):
                time.sleep(0.05)
        shutil.rmtree(self.dir, ignore_errors=True)
