#!/usr/bin/python3 -I
"""Root-local entry point: no credentials in argv/environment; inherited stdin only."""
import sys
# Root must invoke /usr/bin/python3 -I -S. Never import ambient stdlib/site
# modules or read credential stdin under a non-isolated interpreter.
if not sys.flags.isolated or not sys.flags.no_site:
    print('proof delivery refused', file=sys.stderr)
    sys.exit(1)

import hashlib
import json
import os
import resource
import stat
from pathlib import Path

try:
    if len(sys.argv) != 3 or sys.argv[1] not in ('--plan', '--deliver'):
        raise ValueError()
    plan_path = Path(sys.argv[2])
    if not plan_path.is_absolute():
        raise ValueError()
    for path in [plan_path, *plan_path.parents]:
        info = path.lstat()
        if stat.S_ISLNK(info.st_mode) or info.st_mode & 0o022 or info.st_uid not in (0, os.getuid()):
            raise ValueError()
    if plan_path.stat().st_mode & 0o077:
        raise ValueError()
    plan = json.loads(plan_path.read_bytes())
    node = Path(plan['nodePath'])
    if not node.is_absolute() or node.is_symlink() or hashlib.sha256(node.read_bytes()).hexdigest() != plan['nodeSha256']:
        raise ValueError()
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    os.umask(0o077)
    os.chdir('/')
    os.execve(str(node), [str(node), str(Path(__file__).resolve().with_name('controller.mjs')), sys.argv[1], str(plan_path)], {'PATH': '/usr/bin:/bin'})
except Exception:
    print('proof delivery refused', file=sys.stderr)
    sys.exit(1)
