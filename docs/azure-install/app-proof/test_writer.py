import unittest
from unittest.mock import Mock, patch
from pathlib import Path
from tempfile import TemporaryDirectory
from contextlib import nullcontext
from email.utils import formatdate
import time
from create_app import Plan,bodies,write_run,AckFailure,WriterArm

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
                      parentRequest="00000000-0000-4000-8000-000000000004",operation="00000000-0000-4000-8000-000000000005")}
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
        arm=self.transport([(201,{"Date":formatdate(usegmt=True),"x-ms-client-request-id":self.records["create-intent"]["parentRequest"]},
                             {"id":p,"tags":{"runId":self.plan.run}})])
        with self.assertRaisesRegex(AckFailure,"PUT_UNCONFIRMED"): write_run(self.plan,self.user,self.store,arm,lambda:True)
        self.assertEqual(self.records["parent201"]["id"],p)
        self.assertIn("put-1",self.records)
        self.assertNotIn("ack-headers-1",self.records)
        self.assertNotIn("cluster201",self.records)

    def test_deferred_cluster_uid_keeps_get_provenance(self):
        from datetime import datetime, timezone
        def read(key):
            if key not in self.records:
                raise FileNotFoundError(key)
            return self.records[key]
        self.store.read.side_effect=read
        p,c,n=self.plan.paths()
        intent=self.records["create-intent"]
        birth=datetime.fromtimestamp(intent["started"],timezone.utc).isoformat()
        props={"nodeResourceGroup":n.split("/")[-1],"provisioningState":"Creating"}
        cluster={"id":c,"tags":{"runId":self.plan.run},"properties":props}
        op=bodies(self.plan,self.user)[2][0]
        headers={"Date":formatdate(usegmt=True),"x-ms-request-id":self.user}
        arm=self.transport([(201,headers,{"id":p,"tags":{"runId":self.plan.run}}),
                            (201,headers,cluster),(201,headers,{"id":op})])
        row={"id":c,"createdTime":birth,"tags":{"runId":self.plan.run}}
        readback=dict(cluster,systemData=None,
                      properties=dict(props,resourceUID="0123456789abcdef01234567",provisioningState="Succeeded"))
        self.arm.call.side_effect=[(404,{})]*4+[(200,readback),(200,{"value":[row]}),
            (200,{"id":n,"managedBy":c,"tags":{"runId":self.plan.run}}),
            (200,{"id":op,"properties":{"provisioningState":"Succeeded"}})]
        write_run(self.plan,self.user,self.store,arm,lambda:True)
        self.assertNotIn("cluster201",self.records)
        self.assertIsNone(self.records["ack-cluster-fields"]["uid"])
        self.assertEqual(self.records["cluster-get-identity"]["uid"],readback["properties"]["resourceUID"])
        self.assertEqual(self.records["cluster-get-identity"]["source"],"GET")
        from create_app import check_cluster_readback
        for changed in (dict(readback,id=p),dict(readback,tags={}),
                        dict(readback,systemData={"createdAt":"2099-01-01T00:00:00Z"}),
                        dict(readback,properties=dict(props,resourceUID=intent["operation"])),
                        dict(readback,tags={"runId":"other"})):
            with self.assertRaises(ValueError):
                check_cluster_readback(self.plan,intent,self.records["ack-headers-1"],
                    self.records["ack-cluster-fields"],changed,readback["properties"]["resourceUID"],
                    dict(id=c,runTag=self.plan.run,createdTime=birth))

    def test_guard_off_or_scope_collision(self):
        for armed in (False,True):
            self.arm.call.return_value=(200,{"id":self.plan.paths()[0]})
            with self.assertRaises(ValueError): write_run(self.plan,self.user,self.store,self.arm,lambda:armed)
            self.arm.put.assert_not_called()

    def test_plan(self):
        ops=bodies(self.plan,self.user)
        self.assertEqual(ops[1][0],self.plan.paths()[1])
        self.assertEqual(len(ops[2][2]["properties"]["template"]["resources"]),8)

    def transport(self, responses):
        from email.message import Message
        from io import BytesIO
        import json
        from types import SimpleNamespace
        arm=WriterArm.__new__(WriterArm)
        opener=Mock()
        arm.auth=SimpleNamespace(authorization=lambda:"fixture",opener=opener)
        streams=[]
        for status, headers, body in responses:
            stream=BytesIO(body if isinstance(body,bytes) else json.dumps(body).encode())
            stream.status=status
            stream.headers=Message()
            for k,v in headers.items(): stream.headers[k]=v
            streams.append(stream)
        def open_response(request, timeout):
            if not streams:
                raise TimeoutError
            result=streams.pop(0)
            result.geturl=lambda:request.full_url
            return result
        opener.open.side_effect=open_response
        arm.call=self.arm.call
        return arm

    def test_rejected_echo_preserves_only_bounded_observations(self):
        p,_,_=self.plan.paths()
        headers={"Date":formatdate(usegmt=True),"x-ms-client-request-id":"unsafe fixture",
                 "X-Other":"private-fixture"}
        arm=self.transport([(201,headers,{"id":p,"tags":{"runId":self.plan.run},"extra":"private-fixture"})])
        with self.assertRaisesRegex(AckFailure,"PUT_ECHO"):
            write_run(self.plan,self.user,self.store,arm,lambda:True)
        self.assertEqual(self.records["ack-headers-0"],dict(status=201,outgoingRequest=self.records["create-intent"]["parentRequest"],providerRequest=None,providerCorrelation=None,requestEcho="<invalid>",httpDate=headers["Date"]))
        self.assertEqual(self.records["ack-body-0"],dict(resourceId=p,runTag=self.plan.run))
        self.assertNotIn("private-fixture",str(self.records))
        self.assertNotIn("parent201",self.records)

    def test_cluster_hook_refusal_has_diagnostics_only(self):
        p,c,_=self.plan.paths()
        a=self.records["create-intent"]
        responses=[(201,{"Date":formatdate(usegmt=True),"x-ms-client-request-id":a[key]},
                       {"id":path,"tags":{"runId":self.plan.run}}) for key,path in
                       (("parentRequest",p),("operation",c))]
        with self.assertRaisesRegex(AckFailure,"PUT_HOOK_REJECTED"):
            write_run(self.plan,self.user,self.store,self.transport(responses),lambda:True)
        self.assertIn("parent201",self.records)
        self.assertIn("ack-headers-1",self.records)
        self.assertEqual(self.records["ack-body-1"]["resourceId"],c)
        self.assertNotIn("cluster201",self.records)

    def test_invalid_body_keeps_headers(self):
        arm=self.transport([(201,{},b"private-fixture")])
        with self.assertRaisesRegex(AckFailure,"PUT_BODY_INVALID"):
            write_run(self.plan,self.user,self.store,arm,lambda:True)
        self.assertEqual(self.records["ack-headers-0"],dict(status=201,outgoingRequest=self.records["create-intent"]["parentRequest"],providerRequest=None,providerCorrelation=None,requestEcho=None,httpDate=None))
        self.assertNotIn("ack-body-0",self.records)
        self.assertNotIn("parent201",self.records)

    def test_optional_echo_for_each_put(self):
        from create_app import check_ack
        provider_id = "00000000-0000-4000-8000-000000000006"
        intent = self.records["create-intent"]
        for index,(path,version,body) in enumerate(bodies(self.plan,self.user)):
            rid = (intent["parentRequest"],intent["operation"],self.user)[index]
            response = {"id":path,"tags":{"runId":self.plan.run},
                        "properties":{"resourceUID":self.user,"nodeResourceGroup":"mc-"+self.plan.run}}
            for echo,provider,error in ((provider_id,provider_id,"PUT_ECHO"),
                                        ("",provider_id,"PUT_ECHO"),(None,None,"PUT_PROVIDER_ID"),
                                        (None,"malformed","PUT_PROVIDER_ID"),(None,provider_id,None)):
                with self.subTest(index=index,echo=echo,provider=provider):
                    headers = {"Date":formatdate(usegmt=True)}
                    if echo is not None: headers["x-ms-client-request-id"]=echo
                    if provider is not None: headers["x-ms-request-id"]=provider
                    arm = self.transport([(201,headers,response)])
                    def send():
                        check_ack(self.store,self.plan,arm,index,path,version,body,rid)
                    if error:
                        with self.assertRaisesRegex(AckFailure,error): send()
                        if index<2: self.assertNotIn(("parent201","cluster201")[index],self.records)
                    else:
                        send()
                        ack=self.records["ack-headers-"+str(index)]
                        self.assertEqual((ack["outgoingRequest"],ack["requestEcho"],ack["providerRequest"]),
                                         (rid,None,provider_id))
                        if index<2: self.assertIn(("parent201","cluster201")[index],self.records)

    def test_cluster_provider_path_spelling(self):
        from app_cleanup import same_id
        from create_app import check_ack
        path, version, body = bodies(self.plan, self.user)[1]
        response_id = path.replace("/resourceGroups/", "/resourcegroups/")
        self.assertNotEqual(path, response_id)
        for invalid in (path + "/", path + "?v=1", path + "#fragment", path + "/child",
                        path.replace("/providers/", "//providers/"),
                        path.replace("/providers/", "/%70roviders/"),
                        path.replace("managedClusters", "managedCluſters"),
                        path.replace(self.plan.run, "foreign")):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                same_id(invalid, path)
        response = {"id": response_id, "tags": {"runId": self.plan.run},
                    "properties": {"resourceUID": self.user, "nodeResourceGroup": "mc-"+self.plan.run}}
        arm = self.transport([(201, {"Date": formatdate(usegmt=True),
                                     "x-ms-request-id": self.user}, response)])
        check_ack(self.store, self.plan, arm, 1, path, version, body,
                  self.records["create-intent"]["operation"])
        self.assertEqual(self.records["ack-body-1"]["resourceId"], response_id)
        self.assertEqual(self.records["cluster201"]["cluster"], path)

    def test_missing_echo_refuses_unreliable_provider_evidence(self):
        from email.message import Message
        from create_app import check_ack

        intent = self.records["create-intent"]
        now = intent["started"]
        provider = "00000000-0000-4000-8000-000000000006"
        request = ("x-ms-request-id", provider)
        correlation = ("x-ms-correlation-request-id", provider)
        cases = [
            (now - 1, [request], "PUT_DATE_INVALID"),
            (now + 61, [request], "PUT_DATE_INVALID"),
            (now, [request, request], "PUT_PROVIDER_ID"),
            (now, [correlation, correlation], "PUT_PROVIDER_ID"),
            (now, [request, (correlation[0], "invalid")], "PUT_PROVIDER_ID"),
            (now, [correlation, (request[0], "invalid")], "PUT_PROVIDER_ID"),
        ]
        for index, (path, version, body) in enumerate(bodies(self.plan, self.user)):
            rid = (intent["parentRequest"], intent["operation"], self.user)[index]
            response = {"id":path, "tags":{"runId":self.plan.run},
                        "properties":{"resourceUID":self.user,"nodeResourceGroup":"mc-"+self.plan.run}}
            for stamp, ids, code in cases:
                with self.subTest(index=index, stamp=stamp, ids=ids):
                    headers = Message()
                    headers["Date"] = formatdate(stamp, usegmt=True)
                    for key, value in ids:
                        headers[key] = value
                    arm = self.transport([(201, headers, response)])
                    with patch("create_app.time.time", return_value=now), self.assertRaisesRegex(AckFailure, code):
                        check_ack(self.store, self.plan, arm, index, path, version, body, rid)
                    self.assertNotIn("parent201", self.records)
                    self.assertNotIn("cluster201", self.records)
