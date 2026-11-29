"""Memory-only, reopenable kubeconfig FD. Public program; secret packet is stdin."""
import sys
if not sys.flags.isolated or not sys.flags.no_site:
    print('kubernetes bridge refused', file=sys.stderr)
    sys.exit(1)

import fcntl
import json
import os
import resource
import subprocess
import threading

proc = None
read_fd = write_fd = None
try:
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    os.umask(0o077)
    timeout = int(sys.argv[1]) / 1000
    if not 0 < timeout <= 20:
        raise ValueError()
    packet = json.loads(sys.stdin.buffer.read(262145))
    if set(packet) != {'kubeconfig', 'frame'}:
        raise ValueError()
    config = json.dumps(packet['kubeconfig'], separators=(',', ':')).encode()
    frame = json.dumps(packet['frame'], separators=(',', ':')).encode() if packet['frame'] is not None else b''
    if len(config) > 196608 or len(frame) > 32768:
        raise ValueError()
    writer = None
    if hasattr(os, 'memfd_create'):
        read_fd = os.memfd_create('proof-kubeconfig', os.MFD_CLOEXEC | os.MFD_ALLOW_SEALING)
        offset = 0
        while offset < len(config):
            offset += os.write(read_fd, config[offset:])
        os.lseek(read_fd, 0, os.SEEK_SET)
        seals = fcntl.F_SEAL_WRITE | fcntl.F_SEAL_SHRINK | fcntl.F_SEAL_GROW | fcntl.F_SEAL_SEAL
        fcntl.fcntl(read_fd, fcntl.F_ADD_SEALS, seals)
        if fcntl.fcntl(read_fd, fcntl.F_GET_SEALS) & seals != seals:
            raise ValueError()
    else:
        # macOS: real POSIX pipe, not Node's socketpair. Writer runs after spawn
        # and concurrently with stdin so pipe capacity cannot deadlock startup.
        read_fd, write_fd = os.pipe()
        def write_config():
            try:
                offset = 0
                while offset < len(config):
                    offset += os.write(write_fd, config[offset:])
            except OSError:
                pass
            finally:
                os.close(write_fd)
        writer = threading.Thread(target=write_config, daemon=True)
    argv = [sys.argv[2], '--kubeconfig=/dev/fd/' + str(read_fd), *sys.argv[3:]]
    proc = subprocess.Popen(argv, stdin=subprocess.PIPE, close_fds=True, pass_fds=(read_fd,), env={'PATH': '/usr/bin:/bin'}, cwd='/')
    os.close(read_fd)
    read_fd = None
    if writer:
        writer.start()
    proc.communicate(input=frame, timeout=timeout)
    if proc.returncode != 0:
        raise ValueError()
    if writer:
        writer.join(timeout=1)
        if writer.is_alive():
            raise ValueError()
except Exception:
    if proc and proc.poll() is None:
        proc.kill()
        try:
            proc.wait(timeout=1)
        except Exception:
            pass
    # Never print exception/provider content or the packet.
    print('kubernetes bridge refused', file=sys.stderr)
    sys.exit(1)
finally:
    if read_fd is not None:
        os.close(read_fd)
