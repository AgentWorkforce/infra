import unittest
from unittest.mock import Mock, patch
from pathlib import Path
from tempfile import TemporaryDirectory
from contextlib import nullcontext
from email.utils import formatdate
import time
from create_app import Plan,bodies,write_run

class WriterTest(unittest.TestCase):
    def setUp(self):
        self.plan=Plan("00000000-0000-4000-8000-000000000001","araz0000000000abcd","araz0000000000abcd")
        self.tmp=TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.store=Mock(folder=Path(self.tmp.name))
        self.store.lock.return_value=nullcontext()
        p,c,n=self.plan.paths()
        self.records={"create-intent":dict(parent=p,cluster=c,nodes=n,run=self.plan.run,
                      storage="st"+self.plan.run,registry="acr"+self.plan.run,absentIds=[p,c,n],started=int(time.time()),
                      parentRequest="request",operation="cluster")}
        self.store.read.side_effect=self.records.__getitem__
        self.store.put.side_effect=lambda k,v:self.records.__setitem__(k,v)
        self.arm=Mock()
        self.arm.call.return_value=(404,{})
        from bind_template import bind
        import hashlib
        self.user="00000000-0000-4000-8000-000000000003"
        patched=patch("bind_template.publisher_digest",return_value=hashlib.sha256(self.user.encode()).hexdigest())
        patched.start()
        self.addCleanup(patched.stop)

    def test_lost_cluster_ack_retains_parent(self):
        p,_,_=self.plan.paths()
        self.arm.put.side_effect=[(201,{"Date":formatdate(usegmt=True),"x-ms-client-request-id":"request"},
                                  {"id":p,"tags":{"runId":self.plan.run}}),TimeoutError()]
        with self.assertRaises(TimeoutError): write_run(self.plan,self.user,self.store,self.arm,lambda:True)
        self.assertEqual(self.records["parent201"]["id"],p)
        self.assertIn("put-1",self.records)
        self.assertNotIn("cluster201",self.records)

    def test_guard_off_or_scope_collision(self):
        for armed in (False,True):
            self.arm.call.return_value=(200,{"id":self.plan.paths()[0]})
            with self.assertRaises(ValueError): write_run(self.plan,self.user,self.store,self.arm,lambda:armed)
            self.arm.put.assert_not_called()

    def test_plan(self):
        ops=bodies(self.plan,self.user)
        self.assertEqual(ops[1][0],self.plan.paths()[1])
        self.assertEqual(len(ops[2][2]["properties"]["template"]["resources"]),8)
