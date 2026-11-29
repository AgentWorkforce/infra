"""App-only cleanup orchestration for a protected Root adapter. No cloud client."""
from dataclasses import dataclass
import re
from uuid import UUID


def require(condition, message):
    if not condition:
        raise ValueError(message)


@dataclass(frozen=True)
class Plan:
    subscription: str
    run: str
    cluster_name: str

    def paths(self):
        UUID(self.subscription)
        require(re.fullmatch(r"araz[0-9]{10}[a-f0-9]{4}", self.run), "invalid run")
        require(re.fullmatch(r"[a-z][a-z0-9-]{0,61}[a-z0-9]", self.cluster_name), "invalid cluster")
        prefix = f"/subscriptions/{self.subscription}/resourceGroups/"
        parent = prefix + "rg-" + self.run
        cluster = parent + "/providers/Microsoft.ContainerService/managedClusters/" + self.cluster_name
        return parent, cluster, prefix + "mc-" + self.run


def match(record, **fields):
    require(isinstance(record, dict) and all(record.get(k) == v for k, v in fields.items()),
            "ownership receipt mismatch")


def identity(record, key):
    value = record[key]
    require(isinstance(value, str) and value.strip(), "missing birth identity")
    return value


def inventory(view, expected, path):
    # Each entry maps a canonical resource ID to independently recorded birth evidence.
    actual = view["inventory"]
    require(view["inventoryComplete"] is True and isinstance(actual, dict)
            and isinstance(expected, dict), "incomplete inventory")
    for resource, birth in actual.items():
        require(resource.startswith(path + "/providers/") and expected.get(resource) == birth
                and isinstance(birth, str) and birth.strip(), "unexpected resource or birth")


def guarded_cleanup(adapter, plan, journal):
    parent, cluster, nodes = plan.paths()
    fresh = journal["parent201"]
    match(fresh, status=201, id=parent, run=plan.run, previouslyAbsent=True)
    parent_birth = identity(fresh, "birth")
    intent = journal["intent"]
    match(intent, cluster=cluster, parent=parent, nodes=nodes, run=plan.run)
    provider = journal["providerBirth"]
    match(provider, cluster=cluster, operation=identity(intent, "operation"), nodes=nodes)
    uid = identity(provider, "uid")
    node_birth = identity(provider, "nodeBirth")

    def verify_nodes(group):
        match(group, id=nodes, birth=node_birth, managedBy=cluster)
        require(group["tags"].get("runId", plan.run) == plan.run, "conflicting node tag")
        inventory(group, journal["nodeInventory"], nodes)

    receipt = dict(run=plan.run, parent=parent, parentBirth=parent_birth,
                   cluster=cluster, uid=uid, nodes=nodes, nodeBirth=node_birth)
    with adapter.single_operator(plan):
        view = adapter.read(plan)
        if view["parent"] is not None:
            for attempt in range(2):
                if attempt:
                    view = adapter.read(plan)
                match(view["parent"], id=parent, birth=parent_birth, run=plan.run)
                match(view["cluster"], id=cluster, uid=uid, nodes=nodes, run=plan.run)
                inventory(view["parent"], journal["parentInventory"], parent)
                require(view["parent"]["inventory"].get(cluster) == uid, "missing cluster inventory")
                verify_nodes(view["nodes"])
            adapter.checkpoint(receipt)  # durable before potentially ambiguous submission
            adapter.delete_and_wait(parent)
        # Also handles a resumed run after the parent disappeared.
        for attempt in range(2):
            view = adapter.read(plan)
            require(view["parent"] is None and view["cluster"] is None, "parent still present")
            if view["nodes"] is None:
                return
            require(node_birth != "managedBy-only", "orphan incarnation unknown; retain for Root")
            require(adapter.previous_checkpoint() == receipt, "missing prior relationship receipt")
            verify_nodes(view["nodes"])
        adapter.delete_and_wait(nodes)
        view = adapter.read(plan)
        require(all(view[key] is None for key in ("parent", "cluster", "nodes")), "cleanup incomplete")
