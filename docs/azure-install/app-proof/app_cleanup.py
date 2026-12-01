#!/usr/bin/env python3
"""Protected app proof cleanup. Run with python3 -I via the installed entrypoint."""
import argparse
from contextlib import contextmanager, nullcontext
from datetime import datetime, timezone
from email.utils import parsedate_to_datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys
import tempfile
import time
from types import ModuleType
from urllib.error import HTTPError, URLError
from urllib.parse import urlsplit
from urllib.request import Request
from uuid import UUID, uuid4, uuid5

sys.path.insert(0, str(Path(__file__).resolve().parent))
from guard import Plan, guarded_cleanup, require
import static_storage

BINDING = Path("/etc/azure-app-proof/subscription-id")
BASE = Path("/var/lib/azure-app-proof")
AUTH_PATH = BINDING.with_name("auth-helper-path")
AUTH_HASH = "12d830586da8bf288ccfcd7b73f6c51d8181ca06745e85eb2f32c0f9a5efe087"
HOST = "https://management.azure.com"
RG = "?api-version=2022-09-01"
AKS = "?api-version=2025-10-01"
LIMIT = 4 * 1024 * 1024


def protected(path, directory=False):
    s = path.lstat()
    expected = stat.S_ISDIR if directory else stat.S_ISREG
    require(expected(s.st_mode) and s.st_uid == 0 and not s.st_mode & 0o077, "unsafe custody")


def subscription():
    protected(BINDING.parent, True)
    protected(BINDING)
    return str(UUID(BINDING.read_text().strip()))


def syncdir(path):
    fd = os.open(path, os.O_DIRECTORY | os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


class Store:
    def __init__(self, plan):
        plan.paths()
        require(os.geteuid() == 0, "root required")
        for folder in (BASE, BASE / plan.run):
            folder.mkdir(mode=0o700, exist_ok=True)
            protected(folder, True)
            syncdir(folder.parent)
        self.folder = folder

    @contextmanager
    def lock(self):
        fd = os.open(self.folder / "lock", os.O_NOFOLLOW | os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            yield
        finally:
            os.close(fd)

    def read(self, key):
        path = self.folder / key
        protected(path)
        return json.loads(path.read_bytes())

    def put(self, key, value):
        # Immutable, idempotent records; never replace a conflicting receipt.
        target = self.folder / key
        with tempfile.NamedTemporaryFile(dir=self.folder, delete=False) as out:
            tmp = Path(out.name)
            try:
                out.write(json.dumps(value, sort_keys=True).encode())
                out.flush()
                os.fsync(out.fileno())
                try:
                    os.link(tmp, target)
                except FileExistsError:
                    require(self.read(key) == value, "journal collision")
                syncdir(self.folder)
            finally:
                tmp.unlink(missing_ok=True)


class Arm:
    def __init__(self):
        # Reuse only authentication from the independently reviewed root consumer.
        protected(AUTH_PATH.parent, True)
        protected(AUTH_PATH)
        helper = Path(AUTH_PATH.read_text().strip())
        require(helper.is_absolute() and helper == helper.resolve(strict=True), "invalid auth helper path")
        code = helper.read_bytes()
        require(hashlib.sha256(code).hexdigest() == AUTH_HASH, "auth helper digest")
        module = ModuleType("pinned_auth")
        exec(compile(code, str(helper), "exec"), module.__dict__)
        self.subscription = subscription()
        require(module.SUBSCRIPTION == self.subscription, "auth helper subscription mismatch")
        self.auth = module.Arm()
        self.deadline = time.monotonic() + 6600

    def call(self, method, url):
        require(url.startswith(HOST + "/subscriptions/" + self.subscription + "/"), "invalid ARM scope")
        remaining = self.deadline - time.monotonic()
        require(remaining > 0, "overall timeout")
        req = Request(url, method=method, headers={"Authorization":self.auth.authorization()})
        try:
            with self.auth.opener.open(req, timeout=min(30, remaining)) as r:
                raw = r.read(LIMIT + 1)
                require(len(raw) <= LIMIT, "oversize response")
                return r.status, json.loads(raw) if raw else {}
        except HTTPError as e:
            if e.code == 404:
                # An unsupported API/version/route must never stand for absence.
                raw = e.read(65537)
                if len(raw) <= 65536 and json.loads(raw)["error"]["code"] in (
                    "ResourceNotFound", "ResourceGroupNotFound"):
                    return 404, {}
            raise ValueError(f"ARM HTTP {e.code}") from None


def created(obj):
    value = obj["systemData"]["createdAt"]
    require(datetime.fromisoformat(value.replace("Z", "+00:00")).tzinfo is not None, "birth timestamp")
    return value


CLUSTER_UID = r"(?:[a-f0-9]{24}|[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12})"


def cluster_uid(value):
    require(isinstance(value, str) and re.fullmatch(CLUSTER_UID, value)
            and value.replace("-", "").strip("0"), "invalid AKS resourceUID")
    return value


def matches_arm_id(value, target):
    """Compare a provider ID with the complete, locally constructed ASCII ARM path."""
    return isinstance(value, str) and value.isascii() and value.lower() == target.lower()


def same_id(value, target):
    require(matches_arm_id(value, target), "unexpected ARM id")


class Adapter:
    def __init__(self, plan, arm, store, check=False):
        self.parent, self.cluster, self.nodes = plan.paths()
        self.arm, self.store, self.check = arm, store, check
        self.static_expected = None

    def get(self, path, version):
        status, obj = self.arm.call("GET", HOST + path + version)
        if status == 404:
            return None
        require(status == 200, "unexpected GET status")
        same_id(obj["id"], path)
        return obj

    def items(self, group, *, partial=False, cluster_birth=False):
        path = group + "/resources"
        url = HOST + path + "?api-version=2021-04-01&$expand=createdTime"
        items = {}
        seen = set()
        while url:
            parsed = urlsplit(url)
            require(parsed.scheme == "https" and parsed.netloc == "management.azure.com"
                    and parsed.path.casefold() == path.casefold() and not parsed.fragment
                    and url not in seen and len(seen) < 64, "invalid inventory continuation")
            seen.add(url)
            status, page = self.arm.call("GET", url)
            require(status == 200 and isinstance(page["value"], list), "incomplete inventory")
            for row in page["value"]:
                rid = row["id"]
                require(isinstance(rid, str) and rid.isascii() and rid.casefold().startswith(group.casefold() + "/providers/"), "foreign resource")
                key = group + "/providers/" + rid[len(group + "/providers/"):].lower()
                if rid.casefold() == self.cluster.casefold():
                    key = self.cluster
                require(key not in items and len(items) < 4096, "invalid inventory cardinality")
                if cluster_birth:
                    items[key] = ({"id":rid, "runTag":(row.get("tags") or {}).get("runId"),
                                   "createdTime":row.get("createdTime")} if key == self.cluster else None)
                    continue
                if partial:
                    items[key] = row.get("tags") or {}
                    continue
                items[key] = row["createdTime"]
                require(isinstance(items[key], str) and items[key], "missing inventory birth")
            url = page.get("nextLink")
            require(url is None or isinstance(url, str) and bool(url), "invalid continuation")
        return items

    def cluster_birth_row(self, plan):
        row = self.items(self.parent, cluster_birth=True).get(self.cluster)
        require(row and row["runTag"] == plan.run, "missing or foreign cluster inventory row")
        return row

    def read(self, plan):
        result = {}
        for key, path in (("parent",self.parent), ("nodes",self.nodes)):
            obj = self.get(path, RG)
            result[key] = None
            if obj is not None:
                tags = obj.get("tags") or {}
                observed = (obj.get("systemData") or {}).get("createdAt")
                if key == "parent":
                    receipt = self.store.read("parent201")
                    if receipt.get("createdAt"):
                        require(created(obj) == receipt["createdAt"], "parent recreated")
                    # Correlated journal under Root custody, not an ARM incarnation field.
                    birth = receipt["birth"]
                else:
                    birth = created(obj) if observed else "managedBy-only"
                result[key] = dict(id=path, birth=birth, tags=tags, run=tags.get("runId"),
                                   inventory=self.items(path), inventoryComplete=True)
                if key == "nodes":
                    same_id(obj["managedBy"], self.cluster)
                    result[key]["managedBy"] = self.cluster
        obj = self.get(self.cluster, AKS)
        result["cluster"] = None
        if obj is not None:
            props = obj["properties"]
            require(props["nodeResourceGroup"].casefold() == self.nodes.split("/")[-1].casefold(), "node group")
            uid = cluster_uid(props["resourceUID"])
            result["cluster"] = dict(id=self.cluster, uid=uid, nodes=self.nodes, run=obj["tags"]["runId"])
            if result["parent"] and self.cluster in result["parent"]["inventory"]:
                result["parent"]["inventory"][self.cluster] = uid
        if self.static_expected is not None:
            static_storage.recheck_disks(self, plan, self.store)
            static_storage.verify_view(result, plan, self.store, allow_pending=True)
        return result

    def single_operator(self, plan):
        return nullcontext()  # outer CLI lock spans all reads and operations

    def previous_checkpoint(self):
        return self.store.read("checkpoint")

    def checkpoint(self, receipt):
        if self.check:
            raise Checked
        self.store.put("checkpoint", receipt)

    def delete_and_wait(self, path):
        require(path in (self.parent, self.nodes), "outside cleanup scope")
        if self.check:
            raise Checked
        # Persist submission intent first. Lost response never causes automatic re-DELETE.
        key = "delete-parent" if path == self.parent else "delete-nodes"
        if not (self.store.folder / key).exists():
            self.store.put(key, {"path":path})
            status, _ = self.arm.call("DELETE", HOST + path + RG)
            require(status in (200, 202, 204), "ambiguous delete")
        for _ in range(220):
            if self.get(path, RG) is None:
                return
            time.sleep(30)
        raise ValueError("delete pending or ambiguous")


class Checked(Exception):
    pass


def record_parent(store, plan, status, response, request_id, http_date):
    """Writer-only hook after transport correlation; request_id identifies the submission."""
    intent = store.read("create-intent")
    parent, _, _ = plan.paths()
    require(status == 201 and request_id == intent["parentRequest"], "not matching 201")
    same_id(response["id"], parent)
    require(response["tags"]["runId"] == plan.run, "wrong parent run")
    require(intent["absentIds"] == list(plan.paths()), "missing absence observations")
    received = parsedate_to_datetime(http_date)
    require(received.utcoffset() == timezone.utc.utcoffset(received) and
            intent["started"] <= received.timestamp() <= time.time() + 60, "invalid create date")
    observed = (response.get("systemData") or {}).get("createdAt")
    store.put("parent201", dict(status=201, id=parent, run=plan.run, previouslyAbsent=True,
                                birth=request_id + "@" + received.isoformat(), httpDate=http_date,
                                createdAt=created(response) if observed else None))


def record_cluster(store, plan, status, response, request_id):
    """Trusted create response only; a later arbitrary GET cannot replace this hook."""
    intent = store.read("create-intent")
    _, cluster, nodes = plan.paths()
    require(status == 201 and request_id == intent["operation"], "wrong cluster create")
    same_id(response["id"], cluster)
    require(response["tags"]["runId"] == plan.run and
            response["properties"]["nodeResourceGroup"].casefold() == nodes.split("/")[-1].casefold(),
            "unexpected cluster")
    store.put("cluster201", dict(cluster=cluster, operation=request_id,
                                 uid=cluster_uid(response["properties"]["resourceUID"]), nodes=nodes))


def cluster_identity(store):
    try:
        return store.read("cluster201")
    except FileNotFoundError:
        return store.read("cluster-get-identity")


def record_node_birth(store, plan, response):
    """Root ingests the original AKS-created group readback during creation."""
    _, cluster, nodes = plan.paths()
    cluster_identity(store)
    same_id(response["id"], nodes)
    same_id(response["managedBy"], cluster)
    require((response.get("tags") or {}).get("runId", plan.run) == plan.run, "wrong node tag")
    store.put("node-birth", {"birth":created(response) if (response.get("systemData") or {}).get("createdAt") else "managedBy-only"})


def record_inventory(store, plan, group, planned_ids, operation_resources):
    """Consume exact reviewed IDs and independent creator operation result rows.

    Rows contain ARM id and createdTime. Do not feed cleanup list results here.
    """
    parent, cluster, nodes = plan.paths()
    require(group in (parent, nodes), "inventory scope")
    expected = {}
    for row in operation_resources:
        rid = row["id"]
        prefix = group + "/providers/"
        require(isinstance(rid, str) and rid.isascii() and rid.casefold().startswith(prefix.casefold()), "foreign creator receipt")
        key = prefix + rid[len(prefix):].lower()
        birth = row["createdTime"]
        require(isinstance(birth, str) and bool(birth), "missing resource birth")
        if rid.casefold() == cluster.casefold():
            key = cluster
            birth = cluster_identity(store)["uid"]
        require(key not in expected, "duplicate creator receipt")
        expected[key] = birth
    require({i.casefold() for i in planned_ids} == {i.casefold() for i in expected},
            "creator receipts differ from planned ids")
    store.put("parent-inventory" if group == parent else "node-inventory", expected)


def partial_cleanup(adapter, plan, intent, receipt):
    """Unsealed branch only. Protected lock spans reconciliation and submissions."""
    p, c, n = plan.paths()
    for key, value in dict(parent=p, cluster=c, nodes=n, run=plan.run,
                           absentIds=list(plan.paths())).items():
        require(intent[key] == value, "unbound intent")
    date = parsedate_to_datetime(receipt["httpDate"])
    require(receipt["status"] == 201 and receipt["previouslyAbsent"] is True
            and receipt["id"] == p and receipt["run"] == plan.run
            and date.timestamp() >= intent["started"]
            and receipt["birth"] == intent["parentRequest"] + "@" + date.isoformat(),
            "unbound parent receipt")

    def optional(key):
        try:
            return adapter.store.read(key)
        except FileNotFoundError:
            return None

    def inspect():
        if getattr(adapter, "static_expected", None) is not None:
            adapter.read(plan)  # Repeat static disk UID/profile + closed-inventory fence on every partial recheck.
        parent = adapter.get(p, RG)
        cluster = adapter.get(c, AKS)
        nodes = adapter.get(n, RG)
        if parent is not None:
            require(parent["tags"]["runId"] == plan.run, "parent tag mismatch")
            if receipt.get("createdAt"):
                require(created(parent) == receipt["createdAt"], "parent replaced")
            allowed = {c.casefold()}
            if intent.get("registry"):
                allowed.add((p + "/providers/Microsoft.ContainerRegistry/registries/"
                             + intent["registry"]).casefold())
            metadata = set()
            if intent.get("storage") is not None and optional("put-2") is not None:
                deployment = p + "/providers/Microsoft.Resources/deployments/app-registry"
                require(optional("put-2")["path"] == deployment and intent["storage"] == "st"+plan.run
                        and intent["registry"] == "acr"+plan.run, "unexpected deployment intent")
                account = p + "/providers/Microsoft.Storage/storageAccounts/" + intent["storage"]
                allowed.add(account.casefold())
                service = account + "/blobServices/default"
                metadata.update((deployment, service, service + "/containers/app-proof"))
                registry = p + "/providers/Microsoft.ContainerRegistry/registries/" + intent["registry"]
                roles = [(registry, "8311e382-0749-4cb8-b61a-304f252e45ec"),
                                    (registry, "7f951dda-4ed3-4680-a7ca-43fe172d538d"),
                                    (c, "b1ff04bb-8a4e-4dc4-8eb5-8693973ce19b")]
                if optional("put-2").get("publisherBlobContributor") is True:
                    roles.append((account, "ba92f5b4-2d11-453d-a403-e96b0029c9fe"))
                for scope, role in roles:
                    seed = "-".join((p, plan.run, scope.split("/")[-1], role))
                    assignment = uuid5(UUID("11fb06fb-712d-4ddd-98c7-e71bbd588830"), seed)
                    metadata.add(scope + "/providers/Microsoft.Authorization/roleAssignments/" + str(assignment))
            metadata = {path.casefold() for path in metadata}
            for resource, tags in adapter.items(p, partial=True).items():
                path = resource.casefold()
                require((path in allowed and tags.get("runId") == plan.run)
                        or (path in metadata and tags.get("runId", plan.run) == plan.run),
                        "unexpected parent resource")
        uid = None
        if cluster is not None:
            require(parent is not None and cluster["tags"]["runId"] == plan.run,
                    "cluster ownership mismatch")
            props = cluster["properties"]
            backlink = props.get("nodeResourceGroup")
            if backlink is not None:
                require(backlink.casefold() == n.split("/")[-1].casefold(), "foreign node group")
            original = optional("cluster201") or optional("cluster-get-identity")
            require(original is None or props.get("resourceUID") is not None, "cluster UID unavailable")
            if props.get("resourceUID") is not None:
                uid = cluster_uid(props["resourceUID"])
                require(original is None or original["uid"] == uid, "cluster replaced")
                if original and original.get("inventoryCreatedTime"):
                    row = adapter.cluster_birth_row(plan)
                    require(row["createdTime"] == original["inventoryCreatedTime"], "inventory birth changed")
            if not backlink:
                uid = None
        stamp = None
        if nodes is not None:
            same_id(nodes["managedBy"], c)
            require((nodes.get("tags") or {}).get("runId", plan.run) == plan.run, "node tag")
            for tags in adapter.items(n, partial=True).values():
                require(tags.get("runId", plan.run) == plan.run, "conflicting node resource")
            known_inventory = adapter.static_expected if getattr(adapter, "static_expected", None) is not None else optional("node-inventory")
            if known_inventory is not None:
                require(all(known_inventory.get(k) == v for k,v in adapter.items(n).items()),
                        "unexpected node resource")
            if (nodes.get("systemData") or {}).get("createdAt"):
                stamp = created(nodes)
                original = optional("node-birth")
                require(original is None or original["birth"] == stamp, "node group replaced")
        link = dict(parentBirth=receipt["birth"], cluster=c, uid=uid, nodes=n, nodeBirth=stamp)
        return parent, nodes, link

    def verify_parent():
        parent, nodes, link = inspect()
        if parent is not None and nodes is not None and link["uid"] and link["nodeBirth"]:
            if not adapter.check:
                adapter.store.put("partial-link", link)
        return parent

    def verify_orphan():
        parent, nodes, link = inspect()
        require(parent is None, "parent reappeared")
        if nodes is not None:
            prior = optional("partial-link")
            expected = adapter.static_expected if getattr(adapter, "static_expected", None) is not None else optional("node-inventory")
            require(prior and prior["uid"] and prior["nodeBirth"] and isinstance(expected,dict),
                    "unverified orphan")
            require(dict(link, uid=prior["uid"]) == prior, "orphan relationship changed")
            actual = adapter.items(n)
            require(all(expected.get(k) == v for k,v in actual.items()), "orphan inventory changed")
        return nodes

    for path, verify in ((p,verify_parent), (n,verify_orphan)):
        if verify() is None:
            continue
        if adapter.check:
            raise Checked
        # Re-enter ownership verification before EVERY submission, even after timeout.
        # Persist a bounded attempt count across restarts. Never resend during Deleting.
        for _ in range(220):
            current = verify()
            if current is None:
                break
            if current.get("properties",{}).get("provisioningState","").lower() != "deleting":
                prefix = "partial-delete-" + ("parent" if path == p else "nodes")
                attempt = next((i for i in range(3) if optional(f"{prefix}-{i}") is None), None)
                if attempt is not None:
                    adapter.store.put(f"{prefix}-{attempt}", {"path":path})
                    try:
                        status, _ = adapter.arm.call("DELETE", HOST + path + RG)
                        require(status in (200,202,204,404), "unexpected delete response")
                    except (TimeoutError, URLError, ConnectionError):
                        pass
            time.sleep(30)
        else:
            raise ValueError("partial cleanup wait exceeded")
    parent, nodes, _ = inspect()
    require(parent is None and nodes is None, "partial cleanup incomplete")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=("plan","intent","seal","check","apply"))
    parser.add_argument("run")
    args = parser.parse_args()
    plan = Plan(subscription(), args.run, args.run)
    p, c, n = plan.paths()
    if args.mode == "plan":
        print(json.dumps(dict(parent=p, cluster=c, nodes=n, expiryHours=6)))
        return
    store = Store(plan)
    with store.lock():
        adapter = Adapter(plan, Arm(), store, check=args.mode == "check")
        if args.mode == "intent":
            require(all(adapter.get(path, api) is None for path, api in ((p,RG),(n,RG),(c,AKS))), "collision")
            registry = os.environ["REGISTRY_NAME"]
            require(re.fullmatch(r"[a-z0-9]{5,50}", registry), "invalid intended registry")
            store.put("create-intent", dict(storage="st"+plan.run, registry=registry, parent=p, nodes=n, cluster=c, run=plan.run,
                      absentIds=list(plan.paths()), operation=str(uuid4()), parentRequest=str(uuid4()), started=int(time.time())))
            store.put("static-policy", static_storage.policy(plan))
            return
        intent = store.read("create-intent")
        if (store.folder / "static-baseline").exists():
            adapter.static_expected = static_storage.reconcile(adapter, plan, store, persist=not adapter.check)
        elif (store.folder / "static-policy").exists():
            require(store.read("static-policy") == static_storage.policy(plan), "static policy mismatch")
            require(not any((store.folder / ("static-intent-" + name)).exists() or adapter.get(slot["id"], static_storage.DISK_API) is not None for name, slot in zip(static_storage.SLOTS, static_storage.policy(plan)["slots"])), "unregistered static disk or missing baseline")
        parent = store.read("parent201")
        if args.mode == "seal":
            if adapter.static_expected is not None:
                static_storage.require_reconciled_intents(store)
            cluster = cluster_identity(store)
            view = adapter.read(plan)
            require(view["parent"]["birth"] == parent["birth"] and
                    view["cluster"]["uid"] == cluster["uid"], "birth mismatch")
            # Independently supplied exact ID/birth manifests from protected creator receipts.
            journal = dict(parent201=parent, intent=intent, providerBirth=dict(cluster,nodeBirth=view["nodes"]["birth"]),
                           parentInventory=store.read("parent-inventory"),
                           nodeInventory=adapter.static_expected if adapter.static_expected is not None else store.read("node-inventory"))
            require(view["parent"]["inventory"] == journal["parentInventory"] and
                    view["nodes"]["inventory"] == journal["nodeInventory"], "inventory mismatch")
            require(view["nodes"]["birth"] == store.read("node-birth")["birth"], "node birth mismatch")
            store.put("sealed",journal)
            return
        if args.mode == "apply":
            require(time.time() >= intent["started"] + 21600, "expiry not due")
        try:
            try:
                journal = store.read("sealed")
            except FileNotFoundError:
                journal = None
            if journal is None:
                partial_cleanup(adapter, plan, intent, parent)
            else:
                if adapter.static_expected is not None:
                    journal = dict(journal, nodeInventory=adapter.static_expected)
                guarded_cleanup(adapter, plan, journal)
        except Checked:
            print("ownership verified")
            return
        if args.mode == "apply":
            store.put("complete", {"parentAbsent":p, "clusterAbsent":c, "nodesAbsent":n,
                                   "run":plan.run})
        print("cleanup complete" if args.mode == "apply" else "check complete")


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        print("guard refused or incomplete:", type(error).__name__, file=sys.stderr)
        sys.exit(1)
