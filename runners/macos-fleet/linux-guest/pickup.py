#!/usr/bin/python3 -I
"""Wake one isolated VM for a rerun of a previously verified workflow."""
import fcntl,json,time,subprocess as sp,sys,urllib.request as http
from pathlib import Path
checks={
 'infra':(49832396247,'c22b2dcebf3c49d45130a42468e6cece726bcd16','linuyc-infra'),
 'relay':(49832286954,'2011cebdc8a3778fddd5297b30505d4a30d17302','linuyc-relay-core'),
 'relay-app':(49831023170,'45579aa9a325a7a7799d9ff39342c081a669a7ab','linuyc-relay'),
}
def get(path):
    with http.urlopen(http.Request("https://api.github.com/repos/AgentWorkforce/"+path+"?fresh="+str(time.time_ns()),headers={"User-Agent":"linuyc-ci-queue/1","Cache-Control":"no-cache"}),timeout=10) as response:
        return json.load(response)
def waiting(repo,run_id,sha,label):
    base=f'{repo}/actions/runs/{run_id}'
    run=get(base)
    if not (run["run_attempt"]>1 and run["id"]==run_id and run["head_sha"]==sha and run["event"]=="push"
            and run["head_branch"]=="ci/linuyc-unsigned-1216"
            and run["head_repository"]["full_name"]=="AgentWorkforce/"+repo
            and run["path"]==".github/workflows/linuyc-unsigned.yml"
            and run["status"] in ("queued","in_progress")):return False
    jobs=get(base+'/attempts/'+str(run['run_attempt'])+'/jobs')
    if jobs["total_count"]!=1:return False
    job=jobs["jobs"][0]
    if job["status"]!="queued" or job["labels"]!=[label]:return False
    return job["id"]
def main():
    with Path(__file__).with_name('controller.lock').open('a') as lock:
        try:fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        except BlockingIOError:return
        for repo,check in checks.items():
            try:
                job_id=waiting(repo,*check)
                marker=Path(__file__).with_name(repo+'.last-job')
                if not job_id or (marker.exists() and marker.read_text()==str(job_id)):continue
            except Exception as e:
                print(repo,type(e).__name__,file=sys.stderr)
                continue
            print('Pending trusted check',repo,flush=True)
            if '--check' not in sys.argv:
                fcntl.flock(lock,fcntl.LOCK_UN)
                sp.run(['systemctl','--user','start','relay-ci-linux@'+repo+'.service'],check=True)
                marker.write_text(str(job_id))
            return
if __name__=='__main__':main()
