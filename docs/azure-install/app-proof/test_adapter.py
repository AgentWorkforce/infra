import unittest
from unittest.mock import Mock
from tempfile import TemporaryDirectory
from pathlib import Path
from app_cleanup import (Adapter, HOST, Plan, record_cluster, record_parent,
                         record_inventory)


class AdapterTest(unittest.TestCase):
    def setUp(self):
        self.plan = Plan("00000000-0000-4000-8000-000000000001","araz0000000000abcd","araz0000000000abcd")
        self.p,self.c,self.n = self.plan.paths()
        self.arm = Mock()
        self.store = Mock()
        self.tmp = TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.store.folder = Path(self.tmp.name)
        self.a = Adapter(self.plan,self.arm,self.store)

    def test_opaque_and_legacy_uid_bytes(self):
        from app_cleanup import cluster_uid
        uid = "0123456789abcdef01234567"
        for valid in (uid, "ABCDEF00-0000-0000-0000-000000000001"):
            self.assertEqual(cluster_uid(valid), valid)
        for invalid in (uid.upper(), uid+"0", uid[:-1], " "+uid, None, 123, "0"*24):
            with self.assertRaises(ValueError):
                cluster_uid(invalid)

    def test_generic_cluster_birth_pagination(self):
        url = HOST+self.p+"/resources?$skiptoken=next"
        row = dict(id=self.c, tags={"runId":self.plan.run},createdTime="2026-11-29T12:00:00.084941Z")
        self.arm.call.side_effect=[(200,dict(value=[],nextLink=url)),(200,dict(value=[row]))]
        self.assertEqual(self.a.cluster_birth_row(self.plan)["createdTime"],row["createdTime"])
        for rows in ([], [row,row], [dict(row,tags={"runId":"foreign"})]):
            self.arm.call.side_effect=[(200,dict(value=rows))]
            with self.assertRaises(ValueError):
                self.a.cluster_birth_row(self.plan)

    def test_all_pages(self):
        url = HOST+self.n+"/resources?$skiptoken=x"
        row = dict(id=self.n+"/providers/Microsoft.Compute/example/vm",createdTime="T")
        self.arm.call.side_effect = [(200,dict(value=[],nextLink=url)), (200,dict(value=[row]))]
        self.assertEqual(list(self.a.items(self.n).values()), ["T"])

    def test_foreign_continuation_and_errors(self):
        for response in [(200,dict(value=[],nextLink="https://example.invalid/")),
                         (403,{}),(200,{})]:
            self.arm.call.return_value = response
            with self.assertRaises((ValueError, KeyError)): self.a.items(self.n)

    def test_delete_wait_and_ambiguous_resume(self):
        self.store.put.side_effect = lambda k,v: (self.store.folder/k).write_text("submitted")
        self.arm.call.side_effect = [TimeoutError(), (404,{})]
        with self.assertRaises(TimeoutError): self.a.delete_and_wait(self.p)
        self.a.delete_and_wait(self.p)
        self.assertEqual([c.args[0] for c in self.arm.call.call_args_list], ["DELETE","GET"])

    def test_successful_submission_requires_absence(self):
        self.arm.call.side_effect = [(202,{}),(403,{})]
        with self.assertRaises(ValueError): self.a.delete_and_wait(self.p)
        with self.assertRaises(ValueError): self.a.delete_and_wait(self.c)

    def test_unbound_or_absent_creator_receipts(self):
        self.store.read.return_value = dict(parentRequest="r",operation="c",absentIds=list(self.plan.paths()),started=0)
        obj = dict(id=self.p,tags={"runId":self.plan.run},properties={"provisioningState":"Succeeded"})
        record_parent(self.store,self.plan,201,obj,"r","Thu, 01 Jan 1970 00:01:00 GMT")
        for status,echo in [(200,"r"),(201,"other")]:
            with self.assertRaises(ValueError): record_parent(self.store,self.plan,status,obj,echo,"Thu, 01 Jan 1970 00:01:00 GMT")
        with self.assertRaises(ValueError): record_cluster(self.store,self.plan,201,obj,"wrong")
        with self.assertRaises(ValueError): record_inventory(self.store,self.plan,self.n,["missing"],[])
