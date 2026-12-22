"""Exclusive AWS Control cutover. The environment's one-slot apply project owns the run."""
import json
import copy
import re
import signal
import subprocess
import sys
import time
from pathlib import Path

import yaml

KEY = "agentrelay.com/control-cutover"


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def image(obj, container):
    value, = [c["image"] for c in obj["spec"]["template"]["spec"]["containers"] if c["name"] == container]
    require(re.fullmatch(r".+@sha256:[0-9a-f]{64}", value), "expected pinned Control image")
    return value


def complete(job):
    return any(c["type"] == "Complete" and c["status"] == "True" for c in job["status"]["conditions"])


def helm_upgrade(args, deadline, log):
    # Helm's timeout applies per operation. Reserve time for rendering, status writes
    # and graceful cancellation even if the total across operations exceeds the budget.
    wait = int(deadline - time.monotonic()) - 20
    require(wait > 0, "insufficient time for Helm and cleanup; inspect the migration before forward repair")
    log.write_text(f"Helm upgrade started; wait timeout {wait}s\n")
    with subprocess.Popen([*args, "--timeout", f"{wait}s"], stdout=subprocess.DEVNULL,
                          stderr=subprocess.PIPE) as proc:
        try:
            _, stderr = proc.communicate(timeout=max(0, deadline - time.monotonic() - 10))
        except (subprocess.TimeoutExpired, SystemExit, KeyboardInterrupt) as error:
            proc.terminate()
            try:
                proc.communicate(timeout=max(0, min(10, deadline - time.monotonic())))
                status = "sent SIGTERM"
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
                status = "forced stop after SIGTERM"
            reason = f"Helm interrupted ({status}); inspect history for pending-upgrade before repair"
            with log.open("a") as stream:
                print(reason, file=stream)
            raise RuntimeError(reason) from error

    # Classify stderr by known phrases. Neither raw stderr nor chart NOTES are safe to upload.
    reason = "upgrade complete"
    if proc.returncode:
        reason = "unclassified failure; inspect Helm history and Kubernetes events"
        for phrase in ("context deadline exceeded", "timed out waiting", "another operation",
                       "pre-upgrade hooks failed", "post-upgrade hooks failed", "cannot patch",
                       "forbidden", "invalid ownership metadata", "validation failed"):
            if phrase.encode() in stderr.lower():
                reason = phrase
                break
    result = f"Helm upgrade exit {proc.returncode}: {reason}"
    with log.open("a") as stream:
        print(result, file=stream)
    require(proc.returncode == 0, result)


def workloads(manifest, name):
    objects = [o for o in yaml.safe_load_all(manifest) if o]
    deploy, = [o for o in objects if o["kind"] == "Deployment" and o["metadata"]["name"] == name]
    job, = [o for o in objects if o["kind"] == "Job" and o["metadata"]["name"].startswith(name + "-migrate-")]
    return deploy, job


class Cutover:
    def __init__(self, cfg, work, report, run):
        options = cfg["controlCutover"]
        self.release = options["release"]
        release, = [r for r in cfg["releases"] if r["name"] == self.release]
        self.ns = release["namespace"]
        self.name = options["deployment"]
        self.target = "deployment/" + self.name
        self.revision = options["fromRevision"]
        self.previous = options["previousJob"]
        self.budget = options["seconds"]
        self.urls = cfg["health"]
        self.report = report
        self.deadline = None
        require(cfg["snapshot"]["type"] == "rds" and not release.get("waitExclude")
                and 60 <= self.budget <= 900 and options["owner"].strip()
                and self.urls and all(re.fullmatch(r"https://[A-Za-z0-9.-]+/cloud/api/health", u)
                                      for u in self.urls), "require RDS, owner, 60–900s and API health URLs")
        manifest = json.loads((work / f"new-{self.release}.json").read_text())["manifest"]
        self.planned = workloads(manifest, self.name)
        deploy, self.job = copy.deepcopy(self.planned)
        self.job_name = self.job["metadata"]["name"]
        self.new = image(deploy, "api")
        require(deploy["spec"]["replicas"] == 1 and self.previous != self.job_name
                and self.previous.startswith(self.name + "-migrate-")
                and image(self.job, "migrate") == self.new
                and all(o["metadata"].get("namespace", self.ns) == self.ns for o in [deploy, self.job]),
                "expected single-replica Control and a new matching migration")
        # Helm 3 can adopt an existing Job owned by this release. Keep its exact immutable template.
        self.job["metadata"].setdefault("annotations", {}).update({
            "meta.helm.sh/release-name": self.release, "meta.helm.sh/release-namespace": self.ns})
        self.state = dict(run=run, owner=options["owner"], revision=self.revision, target=self.new,
                          job=self.job_name, replicas=1, seconds=self.budget)

    def remaining(self):
        if self.deadline is None:
            return 30
        left = self.deadline - time.monotonic()
        require(left > 0, "cutover deadline exceeded")
        return left

    def command(self, *args, **kwargs):
        # Never include stderr or stdin (potentially secret-bearing manifests) in the report.
        return subprocess.run(args, timeout=self.remaining(), check=True, text=True,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, **kwargs).stdout

    def kube(self, *args, **kwargs):
        return self.command("kubectl", "-n", self.ns, *args, **kwargs)

    def get(self, resource, *args):
        return json.loads(self.kube("get", resource, *args, "-o", "json"))

    def revision_is(self, expected):
        status = json.loads(self.command("helm", "status", self.release, "-n", self.ns, "-o", "json"))
        require(status["version"] == expected and status["info"]["status"] == "deployed",
                "unexpected Helm revision or status")

    def ready(self, deployment):
        status = deployment["status"]
        return (deployment["spec"]["replicas"] == 1 and
                status.get("observedGeneration") == deployment["metadata"]["generation"] and
                status.get("readyReplicas") == status.get("updatedReplicas") == status.get("replicas") == 1
                and any(a.get("ip") for s in self.get("endpoints/" + self.name).get("subsets", [])
                        for a in s.get("addresses", [])))

    def healthy(self):
        for url in self.urls:
            try:
                code = self.command("curl", "-sS", "-o", "/dev/null", "-w", "%{http_code}",
                                    "--max-time", "8", url)
            except subprocess.CalledProcessError:
                return False
            if code != "200":
                return False
        return True

    def baseline(self):
        self.revision_is(self.revision)
        dep = self.get(self.target)
        meta = dep["metadata"]
        require(KEY not in meta["annotations"] and
                meta["annotations"]["meta.helm.sh/release-name"] == self.release and self.ready(dep),
                "Control unavailable, wrong owner or unresolved cutover")
        selector = dep["spec"]["selector"]
        require(selector["matchLabels"] and not selector.get("matchExpressions"), "unexpected selector")
        self.selector = ",".join(f"{k}={v}" for k, v in selector["matchLabels"].items())
        previous = self.get("job/" + self.previous)
        old = image(dep, "api")
        require(complete(previous) and image(previous, "migrate") == old and old != self.new
                and previous["metadata"]["annotations"]["meta.helm.sh/release-name"] == self.release,
                "verify previous migration and image")
        self.state.update(previous=old, uid=meta["uid"])
        self.kube("create", "--dry-run=server", "-f", "-", input=json.dumps(self.job))
        require(self.healthy(), "external API unavailable")
        return dep

    def mark(self, dep, phase, replicas=None):
        meta = dep["metadata"]
        expected = None if phase == "draining" else json.dumps(self.state)
        require(meta["uid"] == self.state["uid"] and meta["annotations"].get(KEY) == expected,
                "cutover ownership lost")
        self.state.update(phase=phase)
        print(json.dumps(self.state), file=sys.stderr, flush=True)
        patch = {"metadata": {"resourceVersion": meta["resourceVersion"],
                              "annotations": {KEY: None if phase == "verified" else json.dumps(self.state)}}}
        if replicas is not None:
            patch["spec"] = {"replicas": replicas}
        self.kube("patch", self.target, "--type=merge", "-p", json.dumps(patch))

    def run(self, helm):
        # Secret sync may invalidate the umbrella chart's live credential checks.
        # Validate again before touching replicas, using the actual upgrade arguments.
        try:
            fresh = json.loads(self.command(*helm, "--dry-run=server", "-o", "json"))
            require(workloads(fresh["manifest"], self.name) == self.planned,
                    "Control Deployment or migration changed after secret sync; re-plan")
        except (subprocess.SubprocessError, ValueError, KeyError, yaml.YAMLError) as error:
            raise RuntimeError("post-sync Helm validation failed before drain; check credentials and re-plan") from error
        dep = self.baseline()
        self.deadline = time.monotonic() + self.budget
        self.state.update(deadlineUnix=int(time.time()) + self.budget,
                          snapshot=(self.report / "snapshot").read_text().strip())
        require(self.state["snapshot"].startswith("rds:"), "missing snapshot")
        self.mark(dep, "draining", 0)
        while True:
            dep = self.get(self.target)
            require(dep["spec"]["replicas"] == 0 and image(dep, "api") == self.state["previous"],
                    "unexpected writer during drain")
            if (dep["status"].get("observedGeneration") == dep["metadata"]["generation"]
                    and not self.get("pods", "-l", self.selector)["items"]):
                break
            time.sleep(min(2, self.remaining()))
        self.revision_is(self.revision)
        require(self.remaining() > 21, "insufficient time before migration; inspect drain before recovery")
        self.mark(dep, "migrating")
        created = json.loads(self.kube("create", "-f", "-", "-o", "json", input=json.dumps(self.job)))
        while True:
            job = self.get("job/" + self.job_name)
            require(job["metadata"]["uid"] == created["metadata"]["uid"] and image(job, "migrate") == self.new,
                    "unexpected migration Job")
            conditions = job.get("status", {}).get("conditions", [])
            require(not any(c["type"] == "Failed" and c["status"] == "True" for c in conditions),
                    "Control migration failed")
            if conditions and complete(job):
                break
            time.sleep(min(2, self.remaining()))
        dep = self.get(self.target)
        require(dep["spec"]["replicas"] == 0 and not self.get("pods", "-l", self.selector)["items"],
                "unexpected writer before upgrade")
        self.mark(dep, "upgrading")
        helm_upgrade(helm, self.deadline, self.report / f"helm-{self.release}.txt")
        self.revision_is(self.revision + 1)
        while True:
            dep = self.get(self.target)
            require(image(dep, "api") == self.new, "unexpected deployed Control image")
            if self.ready(dep) and self.healthy():
                break
            time.sleep(min(2, self.remaining()))
        self.mark(dep, "verified")


if __name__ == "__main__":
    mode, config, directory, output, run_id, *upgrade = sys.argv[1:]
    signal.signal(signal.SIGTERM, lambda *_: sys.exit("cutover interrupted; inspect deployment annotation"))
    try:
        guard = Cutover(json.loads(Path(config).read_text()), Path(directory), Path(output), run_id)
        if mode == "plan":
            print("Exclusive Control outage after RDS snapshot:", json.dumps(guard.state))
        elif mode == "baseline":
            guard.baseline()
        else:
            require(mode == "upgrade" and upgrade[:4] == ["helm", "upgrade", "--install", guard.release],
                    "unexpected upgrade command")
            guard.run(upgrade)
    except Exception as error:
        # Avoid printing parser excerpts, command arguments or untrusted API errors.
        sys.exit(str(error) if isinstance(error, RuntimeError) else f"Control cutover failed: {type(error).__name__}")
