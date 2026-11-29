#!/usr/bin/env python3
"""Protected Root producer for one fresh, timer-guarded Azure app run."""
import argparse
import copy
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import time
from urllib.request import Request
from uuid import uuid4

sys.path.insert(0, str(Path(__file__).resolve().parent))
from app_cleanup import (AKS, HOST, LIMIT, RG, subscription, Adapter, Arm, Plan, Store,
                         record_cluster, record_node_birth, record_parent, require, same_id)
from bind_template import bind


def bodies(plan, publisher):
    parent, cluster, nodes = plan.paths()
    registry = "acr" + plan.run
    template = bind(publisher)
    resource, *rest = copy.deepcopy(template["resources"])
    resource = {k:v for k,v in resource.items() if k not in ("type","apiVersion","name")}
    resource["tags"] = {"runId":plan.run}
    resource["properties"].update(dnsPrefix=plan.run, nodeResourceGroup=nodes.split("/")[-1])
    require("[parameters(" not in json.dumps(resource), "unbound cluster parameter")
    # Cluster was created directly to capture its resource-level HTTP 201.
    for row in rest:
        if "dependsOn" in row:
            row["dependsOn"] = [x for x in row["dependsOn"] if "managedClusters" not in x]
    template["resources"] = rest
    params = dict(runId=plan.run, clusterName=plan.run, nodeGroup=nodes.split("/")[-1],
                  registryName=registry, publisherObjectId=publisher)
    deployment = {"properties":{"mode":"Incremental","template":template,
                                "parameters":{k:{"value":v} for k,v in params.items()}}}
    return [(parent,RG,{"location":"eastus2","tags":{"runId":plan.run}}),
            (cluster,AKS,resource),
            (parent+"/providers/Microsoft.Resources/deployments/app-registry",
             "?api-version=2022-09-01",deployment)]


def digest(body):
    return hashlib.sha256(json.dumps(body,sort_keys=True,separators=(",",":")).encode()).hexdigest()


class WriterArm(Arm):
    def put(self, path, version, body, rid):
        headers = {"Authorization":self.auth.authorization(), "Content-Type":"application/json",
                   "x-ms-client-request-id":rid, "x-ms-return-client-request-id":"true"}
        request = Request(HOST+path+version, method="PUT", headers=headers,
                          data=json.dumps(body).encode())
        with self.auth.opener.open(request, timeout=30) as response:
            raw = response.read(LIMIT+1)
            require(len(raw)<=LIMIT,"oversized provider response")
            return response.status, response.headers, json.loads(raw)


def write_run(plan, publisher, store, arm, armed):
    parent, cluster, nodes = plan.paths()
    ops = bodies(plan,publisher)
    with store.lock():
        intent = store.read("create-intent")
        require(intent["absentIds"] == list(plan.paths()) and intent["run"] == plan.run
                and intent["parent"] == parent and intent["cluster"] == cluster and intent["nodes"] == nodes
                and intent.get("storage") == "st"+plan.run and intent["registry"] == "acr"+plan.run, "wrong armed intent")
        cutoff = intent["started"] + 21600
        require(armed() and time.time()+300 < cutoff, "expiry guard unavailable")
        client = Adapter(plan,arm,store)
        # Immutable once-only claim under the same lock as expiry cleanup.
        require(not (store.folder/"writer-start").exists(), "previous writer; reconcile through guard")
        for path,version in ((parent,RG),(cluster,AKS),(nodes,RG),
                             (parent+"/providers/Microsoft.Storage/storageAccounts/st"+plan.run,
                              "?api-version=2023-05-01")):
            require(client.get(path,version) is None,"fresh scope collision")
        store.put("writer-start", {"digests":[digest(body) for _,_,body in ops]})
        for index,(path,version,body) in enumerate(ops):
            require(armed() and time.time()+300 < cutoff,"guard deadline")
            rid = (intent["parentRequest"],intent["operation"],str(uuid4()))[index]
            journal = {"path":path,"request":rid,"bodyHash":digest(body)}
            if index == 2:
                journal["publisherBlobContributor"] = True
            store.put("put-"+str(index), journal)
            status,headers,response = arm.put(path,version,body,rid)
            if index == 0:
                record_parent(store,plan,status,response,rid,headers.get("x-ms-client-request-id"),headers["Date"])
            elif index == 1:
                record_cluster(store,plan,status,response,headers.get("x-ms-client-request-id"))
            else:
                same_id(response["id"],path)
                require(status in (200,201,202) and headers.get("x-ms-client-request-id")==rid,
                        "deployment acknowledgement")
            if index:
                for _ in range(180):
                    require(time.time()+300 < cutoff,"guard deadline")
                    current = client.get(path,version)
                    require(current is not None,"resource disappeared")
                    state = current["properties"]["provisioningState"]
                    if state == "Succeeded":
                        break
                    require(state in ("Creating","Updating","Running","Accepted","Provisioning"),"provider failure")
                    time.sleep(15)
                else:
                    raise ValueError("bounded wait elapsed")
            if index == 1:
                record_node_birth(store,plan,client.get(nodes,RG))
        store.put("writer-complete", {"run":plan.run,"resources":[p for p,_,_ in ops]})


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("mode",choices=("plan","apply"))
    parser.add_argument("run")
    args = parser.parse_args()
    try:
        plan = Plan(subscription(),args.run,args.run)
        user = os.environ["PUBLISHER_OBJECT_ID"]
        if args.mode=="plan":
            for path,version,body in bodies(plan,user):
                print(json.dumps({"method":"PUT","path":path+version,"body":body,"sha256":digest(body)}))
        else:
            def armed():
                return subprocess.run(["/usr/bin/systemctl","is-active","--quiet",
                                       "azure-app-proof-"+args.run+".timer"]).returncode==0
            write_run(plan,user,Store(plan),WriterArm(),armed)
    except Exception as error:
        print("writer stopped:",type(error).__name__,file=sys.stderr)
        sys.exit(1)
