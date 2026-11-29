import unittest
from datetime import datetime, timezone
from unittest.mock import Mock, patch
from app_cleanup import Arm, Adapter, Plan, partial_cleanup


class PartialTest(unittest.TestCase):
    def setUp(self):
        self.plan = Plan("00000000-0000-4000-8000-000000000001", "araz0000000000abcd", "app")
        self.p,self.c,self.n = self.plan.paths()
        self.intent = dict(parent=self.p,cluster=self.c,nodes=self.n,run=self.plan.run,
                           absentIds=list(self.plan.paths()),started=0,parentRequest="req")
        self.receipt = dict(id=self.p,run=self.plan.run,status=201,previouslyAbsent=True,
                            httpDate="Thu, 01 Jan 1970 00:01:00 GMT",birth="req@1970-01-01T00:01:00+00:00")
        self.arm = Mock(spec=Arm)
        self.store = Mock()
        self.records = {}
        def read(key):
            if key not in self.records: raise FileNotFoundError
            return self.records[key]
        self.store.read.side_effect = read
        self.store.put.side_effect = lambda k,v: self.records.setdefault(k,v)
        self.a = Adapter(self.plan,self.arm,self.store)
        self.live = {self.p:dict(tags={"runId":self.plan.run}),self.c:None,self.n:None}
        self.a.get = lambda path,api:self.live[path]
        self.a.items = Mock(return_value={})
        self.arm.call.side_effect = self.delete
        sleeper = patch("app_cleanup.time.sleep")
        sleeper.start()
        self.addCleanup(sleeper.stop)

    def delete(self,*args):
        self.live[self.p] = self.live[self.c] = None
        return 202,{}
    def run_guard(self):
        partial_cleanup(self.a,self.plan,self.intent,self.receipt)
    def test_opaque_uid_replacement(self):
        uid = "0123456789abcdef01234567"
        self.records["cluster201"] = {"uid": uid}
        self.live[self.c] = dict(tags={"runId":self.plan.run}, properties={
            "resourceUID": uid[:-1]+"8", "nodeResourceGroup":self.n.split("/")[-1]})
        with self.assertRaisesRegex(ValueError, "cluster replaced"):
            self.run_guard()
        self.arm.call.assert_not_called()
        self.live[self.c]["properties"]["resourceUID"] = uid
        self.run_guard()
        self.arm.call.assert_called_once()

    def test_partial_cleanup_with_get_identity(self):
        uid = "0123456789abcdef01234567"
        birth = "2026-11-29T12:00:00.084941Z"
        self.records["cluster-get-identity"] = {"uid": uid, "inventoryCreatedTime": birth}
        props = {"nodeResourceGroup": self.n.split("/")[-1]}
        self.live[self.c] = {"tags": {"runId": self.plan.run}, "properties": props}
        self.a.cluster_birth_row = Mock()
        for actual_uid, actual_birth, reason in (
            (uid[:-1]+"8", birth, "cluster replaced"),
            (None, birth, "cluster UID unavailable"),
            (uid, "2026-11-29T12:30:00Z", "inventory birth changed"),
        ):
            with self.subTest(reason=reason):
                props["resourceUID"] = actual_uid
                self.a.cluster_birth_row.return_value = {"createdTime": actual_birth}
                with self.assertRaisesRegex(ValueError, reason):
                    self.run_guard()
                self.arm.call.assert_not_called()
        props["resourceUID"] = uid
        self.a.cluster_birth_row.return_value = {"createdTime": birth}
        self.run_guard()
        self.arm.call.assert_called_once()

    def test_parent_only(self):
        self.run_guard()
        self.arm.call.assert_called_once()
    def test_lost_cluster_ack_and_unverified_orphan(self):
        self.live[self.c] = dict(tags={"runId":self.plan.run},properties={})
        self.live[self.n] = dict(managedBy=self.c)
        with self.assertRaisesRegex(ValueError,"unverified orphan"): self.run_guard()
        self.arm.call.assert_called_once()
        self.assertIsNone(self.live[self.p])
    def test_unrelated(self):
        self.live[self.n] = dict(managedBy="foreign")
        with self.assertRaises(ValueError): self.run_guard()
        self.arm.call.assert_not_called()
    def test_preexisting(self):
        self.receipt["status"] = 200
        with self.assertRaises(ValueError): self.run_guard()
        self.arm.call.assert_not_called()
    def test_ambiguous_delete_revalidates(self):
        def lost(*args):
            self.live[self.p]["tags"]["runId"] = "foreign"
            raise TimeoutError
        self.arm.call.side_effect = lost
        with self.assertRaises(ValueError): self.run_guard()
        self.arm.call.assert_called_once()
    def test_ambiguous_retry(self):
        def retry(*args):
            if self.arm.call.call_count == 1: raise TimeoutError
            return self.delete()
        self.arm.call.side_effect = retry
        self.run_guard()
        self.assertEqual(self.arm.call.call_count,2)

    def storage_inventory(self):
        self.intent.update(storage="st"+self.plan.run, registry="acr"+self.plan.run)
        deployment = self.p+"/providers/Microsoft.Resources/deployments/app-registry"
        self.records["put-2"] = {"path":deployment}
        account = self.p+"/providers/Microsoft.Storage/storageAccounts/"+self.intent["storage"]
        self.a.items.return_value = {deployment:{}, account:{"runId":self.plan.run},
                                     account+"/blobServices/default":{},
                                     account+"/blobServices/default/containers/app-proof":{}}
        return account

    def test_exact_storage_inventory(self):
        self.storage_inventory()
        self.run_guard()
        self.arm.call.assert_called_once()

    def test_other_container_refused(self):
        account = self.storage_inventory()
        self.a.items.return_value[account+"/blobServices/default/containers/other"] = {}
        with self.assertRaises(ValueError): self.run_guard()
        self.arm.call.assert_not_called()

    def test_storage_without_deployment_intent_refused(self):
        self.storage_inventory()
        del self.records["put-2"]
        with self.assertRaises(ValueError): self.run_guard()
        self.arm.call.assert_not_called()

    def add_storage_assignment(self, assignment):
        account = self.storage_inventory()
        self.a.items.return_value[account+"/providers/Microsoft.Authorization/roleAssignments/"+assignment] = {}

    def test_planned_storage_assignment(self):
        self.add_storage_assignment("f71f6517-1401-5bac-b6de-079dbda1edb9")
        self.records["put-2"]["publisherBlobContributor"] = True
        self.run_guard()
        self.arm.call.assert_called_once()

    def test_legacy_deployment_without_storage_assignment(self):
        self.add_storage_assignment("f71f6517-1401-5bac-b6de-079dbda1edb9")
        with self.assertRaises(ValueError): self.run_guard()
        self.arm.call.assert_not_called()

    def test_unexpected_storage_assignment(self):
        self.add_storage_assignment("00000000-0000-4000-8000-000000000002")
        self.records["put-2"]["publisherBlobContributor"] = True
        with self.assertRaises(ValueError): self.run_guard()
        self.arm.call.assert_not_called()
