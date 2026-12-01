"""Pure static-site candidate manifests, never an installed-readiness claim.

The caller separately validates protected guard source/receipts and fresh namespace
birth evidence. C13's dynamic storage allowset must be explicitly superseded;
these objects must never be silently injected into an old compiled envelope.
"""
import copy
from static_storage import need, policy, digest, SLOTS, CLAIMS


def build(plan, registration, namespace_uid, kube_system_uid):
    from uuid import UUID
    for uid in (namespace_uid, kube_system_uid):
        need(isinstance(uid, str) and str(UUID(uid)) == uid and UUID(uid).int != 0, 'static_namespace_uid')
    p = policy(plan)
    need(set(registration) == {'schema', 'policySha256', 'baselineSha256', 'disks', 'applicationPvcAllowed'}
         and registration['schema'] == 'guard-static-three-disks-registered/v1'
         and registration['policySha256'] == digest(p) and registration['applicationPvcAllowed'] is True
         and len(registration['disks']) == 3, 'static_registration_required')
    disks = registration['disks']
    need([d['slot'] for d in disks] == list(SLOTS)
         and [d['id'] for d in disks] == [s['id'] for s in p['slots']]
         and len({d['uniqueId'] for d in disks}) == 3, 'static_registration_slots')
    # Geometry comes only from the fixed three-slot policy, not caller input.
    sizes = {slot['sizeGiB'] for slot in p['slots']}
    need(len(sizes) == 1, 'static_policy_geometry')
    size_gi = next(iter(sizes))
    size = str(size_gi)+'Gi'
    cls = 'static-'+plan.run
    objects = [{'apiVersion':'storage.k8s.io/v1','kind':'StorageClass','metadata':{'name':cls},
                'provisioner':'kubernetes.io/no-provisioner','allowVolumeExpansion':False,
                'reclaimPolicy':'Retain','volumeBindingMode':'WaitForFirstConsumer'}]
    for slot, disk in zip(p['slots'], disks):
        name = plan.run+'-'+slot['slot']
        labels = {'proof-run':plan.run,'proof-storage-role':'pg' if slot['slot'] != 'relaycast' else 'relaycast'}
        objects.append({'apiVersion':'v1','kind':'PersistentVolume',
                        'metadata':{'name':name,'labels':labels},
                        'spec':{'capacity':{'storage':str(slot['sizeGiB'])+'Gi'},'accessModes':['ReadWriteOnce'],
                                'volumeMode':'Filesystem','persistentVolumeReclaimPolicy':'Retain',
                                'storageClassName':cls,
                                'claimRef':{'namespace':'agent-relay','name':slot['claim']},
                                'csi':{'driver':'disk.csi.azure.com','volumeHandle':disk['id'],'fsType':'ext4'},
                                'nodeAffinity':{'required':{'nodeSelectorTerms':[{'matchExpressions':[{
                                    'key':'topology.kubernetes.io/zone','operator':'In','values':[slot['location']+'-'+slot['zone']]}]}]}}}})
    template = {'accessModes':['ReadWriteOnce'],'storageClassName':cls,'volumeMode':'Filesystem',
                'selector':{'matchLabels':{'proof-run':plan.run,'proof-storage-role':'pg'}},
                'resources':{'requests':{'storage':size}}}
    return {'schema':'static-site-storage-candidate/v1','rootApproved':False,'run':plan.run,
            'namespace':'agent-relay','namespaceUid':namespace_uid,'kubeSystemUid':kube_system_uid,
            'registrationSha256':digest(registration),'objects':objects,
            'cnpgStorage':{'size':size,'storageClass':cls,'pvcTemplate':template},
            'relaycastPvcSpec':{'accessModes':['ReadWriteOnce'],'volumeMode':'Filesystem',
                               'storageClassName':cls,'volumeName':plan.run+'-relaycast',
                               'resources':{'requests':{'storage':size}}},
            'qualification':'STATIC_PROVISIONING_ONLY_NOT_DYNAMIC_CSI_OR_GENERAL_SELF_HEALING',
            'requiredPostBindChecks':{'claims':list(CLAIMS),'distinctDisks':len(p['slots']),'eachGi':size_gi,
                                     'registeredDiskBirths':[
                                         {k:disk[k] for k in ('id','slot','uniqueId','createdAt','inventoryCreatedTime')}
                                         for disk in disks],
                                     'claimRefUidMustEqualActualPvcUid':True,
                                     'cnpgOwnerMustEqualActualClusterUid':True,
                                     'actualNamespaceUidMustRemainUnchanged':True}}
