from contextlib import nullcontext
from copy import deepcopy
import unittest
from guard import Plan, guarded_cleanup


class GuardTest(unittest.TestCase):
    def setUp(self):
        self.plan = Plan("00000000-0000-4000-8000-000000000001", "araz0000000000abcd", "app")
        p, c, n = self.plan.paths()
        run = self.plan.run
        self.j = dict(parent201=dict(status=201, id=p, run=run, previouslyAbsent=True, birth="pb"),
                      intent=dict(cluster=c, parent=p, nodes=n, run=run, operation="op"),
                      providerBirth=dict(cluster=c, nodes=n, operation="op", uid="uid", nodeBirth="nb"),
                      parentInventory={c:"uid"}, nodeInventory={})
        self.v = dict(parent=dict(id=p, birth="pb", run=run, inventory={c:"uid"}, inventoryComplete=True),
                      cluster=dict(id=c, uid="uid", nodes=n, run=run),
                      nodes=dict(id=n, birth="nb", managedBy=c, tags={}, inventory={}, inventoryComplete=True))
        self.calls = []
        self.receipt = None
        self.count = 0
        self.hook = lambda: None

    def single_operator(self, plan): return nullcontext()
    def read(self, plan):
        self.count += 1
        self.hook()
        return deepcopy(self.v)
    def checkpoint(self, receipt): self.receipt = receipt
    def previous_checkpoint(self): return self.receipt
    def delete_and_wait(self, path):
        self.calls.append(path)
        p, _, n = self.plan.paths()
        if path == p:
            self.v.update(parent=None, cluster=None)
        elif path == n:
            self.v["nodes"] = None
        else:
            self.fail("unexpected delete")
    def cleanup(self): guarded_cleanup(self, self.plan, self.j)

    def test_verified_untagged_orphan(self):
        self.cleanup()
        self.assertEqual(self.calls, list(self.plan.paths()[::2]))

    def test_no_parent_delete_on_collision(self):
        changes = [(self.j["parent201"],"status",200), (self.j["providerBirth"],"operation","other"),
                   (self.v["nodes"],"managedBy","other"), (self.v["nodes"],"tags",{"runId":"other"}),
                   (self.v["parent"],"inventoryComplete",False), (self.v["nodes"],"birth",""),
                   (self.v["nodes"],"inventory",{"foreign":"other"})]
        for record, key, value in changes:
            with self.subTest(key=key):
                old = record[key]
                record[key] = value
                with self.assertRaises(ValueError): self.cleanup()
                self.assertFalse(self.calls)
                record[key] = old

    def test_replacement_at_parent_or_orphan_recheck(self):
        for cutoff, target in [(2,"parent"), (4,"nodes")]:
            self.setUp()
            def replace():
                if self.count == cutoff:
                    self.v[target]["birth"] = "replacement"
            self.hook = replace
            with self.assertRaises(ValueError): self.cleanup()
            self.assertEqual(len(self.calls), int(target == "nodes"))

    def test_absent_parent_requires_prior_receipt_for_orphan(self):
        self.v.update(parent=None, cluster=None)
        with self.assertRaises(ValueError): self.cleanup()
        self.assertFalse(self.calls)

    def test_relational_node_proof_allows_parent_only(self):
        self.v["nodes"]["birth"] = "managedBy-only"
        self.j["providerBirth"]["nodeBirth"] = "managedBy-only"
        with self.assertRaisesRegex(ValueError, "orphan incarnation unknown"):
            self.cleanup()
        self.assertEqual(self.calls, [self.plan.paths()[0]])

    def test_aks_removes_nodes(self):
        def remove_nodes():
            if self.count == 3: self.v["nodes"] = None
        self.hook = remove_nodes
        self.cleanup()
        self.assertEqual(self.calls, [self.plan.paths()[0]])
