#!/usr/bin/python3 -I
import fcntl, importlib.util, os, signal, subprocess as sp, sys
from pathlib import Path
os.umask(0o077)
root=Path.home()/".local/share/relay-ci"
spec=importlib.util.spec_from_file_location('fleet',root/'vm-controller.py')
fleet=importlib.util.module_from_spec(spec)
spec.loader.exec_module(fleet)
slots={'relay-app':('linuyc','linux'), 'relay':('linuyc-core','core'), 'infra':('linuyc-infra','infra')}
repo=sys.argv[1] if len(sys.argv)>1 else 'relay-app'
host,slot=slots[repo]
fleet.SLOTS[host]=(slot,repo)
lock=(root/'linux-guest/controller.lock').open('a')
fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
def timed_out(*_):
    raise TimeoutError('VM failed readiness')
signal.signal(signal.SIGALRM,timed_out)
proc=sp.Popen([str(root/'linux-guest/run-vm'),repo],stdin=sp.PIPE,stdout=sp.PIPE)
try:
    signal.alarm(90)
    for line in proc.stdout:
        if line.strip()==b'FLEET_READY':break
    else: raise RuntimeError('Guest failed startup')
    name,data=fleet.mint(host)
    proc.stdin.write(data+b'\n')
    proc.stdin.flush()
    del data
    signal.alarm(0)
    fleet.status(host,'minted '+name)
    print('Single-use runner provisioned',name,flush=True)
    done=False
    for line in proc.stdout:
        if line.strip()==b'FLEET_DONE':done=True
    if proc.wait() or not done:raise RuntimeError('Guest ended without completion')
    fleet.status(host,'guest cleaned '+name)
    print('Guest removed',flush=True)
finally:
    signal.alarm(0)
    proc.stdin.close()
    if proc.poll() is None:
        proc.terminate()
        proc.wait(timeout=15)
