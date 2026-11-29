import json
from pathlib import Path
import unittest
from render_pod import render


class PacketTest(unittest.TestCase):
    def test_template_bounds(self):
        aks, acr, push, pull, admin, account, service, container, contributor = json.loads(Path(__file__).with_name("cluster.json").read_text())["resources"]
        self.assertEqual(account["sku"]["name"], "Standard_LRS")
        self.assertFalse(account["properties"]["allowSharedKeyAccess"])
        scope = "[resourceId('Microsoft.Storage/storageAccounts', variables('storageAccount'))]"
        self.assertEqual(contributor["scope"], scope)
        self.assertEqual(contributor["dependsOn"], [scope])
        self.assertEqual(contributor["properties"], dict(principalType="User",
                         principalId="[parameters('publisherObjectId')]",
                         roleDefinitionId="[subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'ba92f5b4-2d11-453d-a403-e96b0029c9fe')]"))
        self.assertEqual(contributor["name"], "[guid(resourceGroup().id, parameters('runId'), variables('storageAccount'), 'ba92f5b4-2d11-453d-a403-e96b0029c9fe')]")
        self.assertFalse(account["properties"]["allowBlobPublicAccess"])
        self.assertTrue(service["properties"]["isVersioningEnabled"])
        for key in ("deleteRetentionPolicy", "containerDeleteRetentionPolicy"):
            self.assertFalse(service["properties"][key]["enabled"])
        self.assertIn("/default/app-proof", container["name"])
        self.assertEqual(container["properties"]["publicAccess"], "None")
        self.assertEqual(aks["properties"]["kubernetesVersion"], "1.35.9")
        self.assertEqual(push["properties"]["principalType"], "User")
        self.assertEqual(admin["properties"]["principalType"], "User")
        self.assertEqual(admin["properties"]["principalId"], push["properties"]["principalId"])
        self.assertEqual(admin["scope"], "[resourceId('Microsoft.ContainerService/managedClusters', parameters('clusterName'))]")
        self.assertIn("b1ff04bb-8a4e-4dc4-8eb5-8693973ce19b", admin["properties"]["roleDefinitionId"])
        pool, = aks["properties"]["agentPoolProfiles"]
        self.assertEqual((pool["count"], pool["enableAutoScaling"], pool["enableNodePublicIP"]), (2, False, False))
        self.assertEqual(pool["upgradeSettings"], {"maxSurge":"1","maxUnavailable":"0"})
        self.assertEqual(aks["properties"]["autoUpgradeProfile"],
                         {"upgradeChannel":"none","nodeOSUpgradeChannel":"None"})
        peak = pool["count"] + int(pool["upgradeSettings"]["maxSurge"])
        self.assertEqual((peak, pool["vmSize"], pool["osDiskSizeGB"]), (3, "Standard_D8as_v7", 128))
        self.assertEqual(aks["properties"]["networkProfile"]["loadBalancerProfile"]["managedOutboundIPs"]["count"], 1)
        self.assertFalse(acr["properties"]["adminUserEnabled"])
        self.assertFalse(acr["properties"]["anonymousPullEnabled"])
        self.assertEqual(push["scope"], pull["scope"])
        self.assertIn("kubeletidentity", pull["properties"]["principalId"])

    def test_wiring(self):
        image = "testacr.azurecr.io/test@sha256:" + "a"*64
        args = ("testacr", image, image, "fixture", "fixture", "00000000-0000-4000-8000-000000000001")
        pod = render(*args)["spec"]
        self.assertFalse(pod["automountServiceAccountToken"])
        self.assertEqual([v["emptyDir"]["medium"] for v in pod["volumes"]], ["Memory"]*2)
        self.assertEqual(pod["containers"][1]["volumeMounts"], [dict(name="lease", mountPath="/lease", readOnly=True)])
        with self.assertRaises(ValueError):
            render(args[0], "public/image:latest", *args[2:])
