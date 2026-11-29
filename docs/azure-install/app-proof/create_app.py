#!/usr/bin/env python3
"""Protected Root producer for one fresh, timer-guarded Azure app run."""
import argparse
import copy
import hashlib
import json
import os
import re
from pathlib import Path
from email.utils import parsedate_to_datetime
import subprocess
import sys
import time
from urllib.error import HTTPError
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


class AckFailure(Exception):
    """Only fixed local codes may be displayed or persisted."""


def observed(value, pattern):
    if value is None:
        return None
    if isinstance(value, str) and len(value) <= 128 and re.fullmatch(pattern, value):
        return value
    return "<invalid>"


def check_ack(store, plan, arm, index, path, version, body, rid):
    slot = str(index)
    uuid_pattern = r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"
    ack = {}
    def headers_received(status, headers):
        def field(name, pattern):
            values = headers.get_all(name, []) if hasattr(headers,"get_all") else (
                [headers[name]] if name in headers else [])
            return "<invalid>" if len(values)>1 else observed(values[0] if values else None, pattern)

        ack.update(status=status, outgoingRequest=observed(rid,uuid_pattern),
                   requestEcho=field("x-ms-client-request-id",uuid_pattern),
                   providerRequest=field("x-ms-request-id",uuid_pattern),
                   providerCorrelation=field("x-ms-correlation-request-id",uuid_pattern),
                   httpDate=field("Date",r"(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun), [0-9]{2} (?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) [0-9]{4} [0-9]{2}:[0-9]{2}:[0-9]{2} GMT"))
        store.put("ack-headers-"+slot, ack.copy())

    try:
        status, headers, response = arm.put(path, version, body, rid, headers_received)
        resource = response.get("id")
        tags = response.get("tags")
        run = tags.get("runId") if isinstance(tags, dict) else None
        safe_id = None if resource is None else "<unexpected>"
        if isinstance(resource,str) and resource.lower() == path.lower():
            safe_id = resource
        store.put("ack-body-"+slot, dict(resourceId=safe_id, runTag=observed(run,r"araz[0-9]{10}[a-f0-9]{4}")))
        if status not in ((201,) if index < 2 else (200,201,202)):
            raise AckFailure("PUT_STATUS")
        if not ack or ack["status"] != status or ack["outgoingRequest"] != rid:
            raise AckFailure("PUT_REQUEST_PAIR")
        if ack["requestEcho"] is not None and ack["requestEcho"] != rid:
            raise AckFailure("PUT_ECHO")
        if ack["requestEcho"] is None:
            provider = (ack["providerRequest"],ack["providerCorrelation"])
            if not any(provider) or "<invalid>" in provider:
                raise AckFailure("PUT_PROVIDER_ID")
            try:
                date = parsedate_to_datetime(ack["httpDate"]).timestamp()
            except (TypeError, ValueError, OverflowError):
                raise AckFailure("PUT_DATE_INVALID") from None
            if not store.read("create-intent")["started"] <= date <= time.time()+60:
                raise AckFailure("PUT_DATE_INVALID")
        if safe_id in (None,"<unexpected>"):
            raise AckFailure("PUT_RESOURCE_ID")
        if index < 2 and run != plan.run:
            raise AckFailure("PUT_RUN_TAG")
        if index == 0:
            if not headers.get("Date"):
                raise AckFailure("PUT_DATE_MISSING")
            record_parent(store,plan,status,response,rid,headers["Date"])
        elif index == 1:
            record_cluster(store,plan,status,response,rid)
    except Exception as exc:
        code = exc.args[0] if isinstance(exc,AckFailure) else "PUT_UNCONFIRMED"
        if isinstance(exc,(KeyError,ValueError,TypeError,AttributeError,OverflowError)):
            code = "PUT_HOOK_REJECTED"
        store.put("put-failure-"+slot, {"code":code})
        raise AckFailure(code) from None


class WriterArm(Arm):
    def put(self, path, version, body, rid, headers_received):
        headers = {"Authorization":self.auth.authorization(), "Content-Type":"application/json",
                   "x-ms-client-request-id":rid, "x-ms-return-client-request-id":"true"}
        request = Request(HOST+path+version, method="PUT", headers=headers,
                          data=json.dumps(body).encode())
        try:
            opened = self.auth.opener.open(request, timeout=30)
        except HTTPError as error:
            with error:
                headers_received(error.code,error.headers)
            raise AckFailure("PUT_HTTP_ERROR") from None
        with opened as response:
            headers_received(response.status,response.headers)
            if response.geturl() != request.full_url:
                raise AckFailure("PUT_RESPONSE_URL")
            raw = response.read(LIMIT+1)
            if len(raw)>LIMIT:
                raise AckFailure("PUT_BODY_LIMIT")
            try:
                decoded = json.loads(raw)
            except (ValueError, RecursionError):
                raise AckFailure("PUT_BODY_INVALID") from None
            if not isinstance(decoded,dict):
                raise AckFailure("PUT_BODY_INVALID")
            return response.status, response.headers, decoded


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
            check_ack(store,plan,arm,index,path,version,body,rid)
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
        print("writer stopped:",str(error) if isinstance(error,AckFailure) else type(error).__name__,file=sys.stderr)
        sys.exit(1)
