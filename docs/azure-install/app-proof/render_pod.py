"""Render a proof worker Pod to stdout using reviewed private inputs only."""
import argparse
import json
import re
import uuid


def render(registry, worker, receiver, account, container, subscription):
    uuid.UUID(subscription)
    if not re.fullmatch(r"[a-z0-9]{5,50}", registry):
        raise ValueError("invalid registry")
    for image in (worker, receiver):
        if not re.fullmatch(re.escape(registry) + r"\.azurecr\.io/[a-z0-9]+(?:[./_-][a-z0-9]+)*@sha256:[0-9a-f]{64}", image):
            raise ValueError("expected private registry child manifest digest")
    if not re.fullmatch(r"[a-z0-9]{3,24}", account) or not re.fullmatch(r"[a-z0-9][a-z0-9-]{1,61}[a-z0-9]", container) or "--" in container:
        raise ValueError("invalid storage target")
    mounts = [dict(name=n, mountPath="/"+n) for n in ("ctl", "lease")]
    security = dict(runAsNonRoot=True, runAsUser=2201, runAsGroup=2300,
                    allowPrivilegeEscalation=False, readOnlyRootFilesystem=True,
                    capabilities=dict(drop=["ALL"]))
    # The receiver image contract pins its entry script at /app/receiver.mjs.
    rx = dict(name="receiver", image=receiver, securityContext=security,
              resources=dict(requests={"cpu":"25m","memory":"64Mi"},
                             limits={"cpu":"250m","memory":"128Mi"}),
              volumeMounts=mounts, command=["node", "/app/receiver.mjs"],
              args=["serve", "/ctl/socket", "/lease/socket", "$(POD_UID)",
                    subscription, account, container, "r", "60"],
              env=[dict(name="POD_UID", valueFrom=dict(fieldRef=dict(fieldPath="metadata.uid")))])
    setup = dict(name="socket-directories", image=receiver, securityContext=security,
                 resources=dict(requests={"cpu":"10m","memory":"32Mi"},
                                limits={"cpu":"250m","memory":"64Mi"}),
                 volumeMounts=mounts, command=["node", "-e"],
                 args=["const fs=require('node:fs'); for(const [p,m] of [['/ctl/socket',0o700],['/lease/socket',0o750]]){fs.mkdirSync(p,{recursive:true});fs.chmodSync(p,m)}"])
    app = dict(name="worker", image=worker, securityContext=dict(security, runAsUser=2202),
               volumeMounts=[dict(mounts[1], readOnly=True)],
               env=[dict(name="LOCKER_AZURE_AUTH", value="sas-socket"),
                    dict(name="LOCKER_AZURE_SAS_SOCKET", value="/lease/socket/lease.sock")])
    return dict(apiVersion="v1", kind="Pod", metadata=dict(name="private-proof-worker"),
                spec=dict(automountServiceAccountToken=False, nodeSelector={"kubernetes.io/arch":"amd64"},
                          securityContext=dict(fsGroup=2300, seccompProfile=dict(type="RuntimeDefault")),
                          initContainers=[setup], containers=[rx, app],
                          volumes=[dict(name=m["name"], emptyDir=dict(medium="Memory", sizeLimit="1Mi")) for m in mounts]))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("registry", "worker", "receiver", "account", "container", "subscription"):
        parser.add_argument("--"+key, required=True)
    print(json.dumps(render(**vars(parser.parse_args())), indent=2))
