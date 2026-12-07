# Harden a manually created Standard GKE cluster

Start from the regional, private-node, Workload Identity cluster in [the manual installation](0-START-HERE.md). Run the read-only [preflight](existing-cluster-preflight.sh) from the VPN with GCP_PROJECT_ID, GCP_PROJECT_NUMBER, GCP_REGION, GKE_CLUSTER and NAMESPACE exported. Use a fresh receipt before each maintenance window. Check the node pool configuration, PodDisruptionBudgets, backup restore evidence, pending PVCs, local storage, topology and surge quota. Single-writer workloads can require a maintenance outage. Stop on a blocked eviction.

## Replace the node identity

Use the named project for each command. Set P, R and CLUSTER from the validated inputs. Set SA to a dedicated node service account in that project. Create it once after checking its name and ownership. Grant the following project roles with add-iam-policy-binding; grant Artifact Registry Reader at the individual mirror repository in its owning project. Repeat for each required repository. Workload permissions belong on workload identities.

```bash
# Run create once, after confirming the account is absent.
gcloud iam service-accounts create agent-relay-nodes --project "$P"
SA="agent-relay-nodes@$P.iam.gserviceaccount.com"
for role in logging.logWriter monitoring.metricWriter monitoring.viewer stackdriver.resourceMetadata.writer; do
  gcloud projects add-iam-policy-binding "$P" --member="serviceAccount:$SA" --role="roles/$role" --condition=None
done
gcloud artifacts repositories add-iam-policy-binding "$REPO" --project "$MIRROR_PROJECT" --location "$MIRROR_LOCATION" \
  --member="serviceAccount:$SA" --role=roles/artifactregistry.reader
```

Describe the existing pool before creating its replacement. Match zones, per-zone capacity, labels, taints, version, image, disks, networking, metadata mode, autoscaling and shielded settings; check workloads pinned to the old pool name. The following example matches the basic manual recipe. Adapt it to the actual receipt before approval. If the new pool already exists, compare its configuration before continuing.

```bash
gcloud container node-pools create "$NEW_POOL" --project "$P" --location "$R" --cluster "$CLUSTER" \
  --service-account "$SA" --scopes cloud-platform --workload-metadata GKE_METADATA \
  --machine-type e2-standard-4 --disk-type pd-balanced --disk-size 100 --num-nodes 1 \
  --max-surge-upgrade 1 --max-unavailable-upgrade 0
```

Verify every new node is Ready and representative workloads can pull their pinned images, emit logs and metrics and attach their volumes. Keep both pools during migration. Set KUBE_CONTEXT to the verified gke_PROJECT_REGION_CLUSTER context. From that context, list nodes with the old pool label and migrate one at a time:

```bash
kubectl --context "$KUBE_CONTEXT" get nodes -l "cloud.google.com/gke-nodepool=$OLD_POOL"
kubectl --context "$KUBE_CONTEXT" cordon "$OLD_NODE"
kubectl --context "$KUBE_CONTEXT" drain "$OLD_NODE" --ignore-daemonsets --timeout=15m
```

Check replacement pods, readiness and application health after every drain. Preserve PDB and local-data protections. If the drain blocks, inspect the events and uncordon the original node before attempting another. Retire the old pool only after a separately reviewed inventory shows it is empty and the replacement is healthy. Before removing Editor, inventory all VMs, pools, jobs and other services using the default Compute identity across the project. Use Policy Simulator and verify their replacement permissions. Remove only the unconditional binding after approval:

```bash
gcloud projects remove-iam-policy-binding "$P" --role=roles/editor --condition=None \
  --member="serviceAccount:${GCP_PROJECT_NUMBER}-compute@developer.gserviceaccount.com"
```

## Restrict administrative access

Save the prior authorized networks and have a tested customer-controlled recovery identity and access path. Confirm the VPN egress address from the administration workstation. For the manual IP endpoint, replace the authorized ranges with the customer VPN egress CIDR; this replaces the whole list. Check from a fresh VPN session and a separate off-VPN client. Inspect internal endpoint and DNS endpoint access separately.

```bash
gcloud container clusters update "$CLUSTER" --project "$P" --location "$R" \
  --enable-master-authorized-networks --master-authorized-networks "$VPN_EGRESS_CIDR"
```

Inventory the default VPC and firewall rules. If it is shared or still carries workloads, leave it in place. For an unused default VPC, verify default-allow-ssh and default-allow-rdp belong to that VPC, export their source ranges, targets and priority, and remove those two rules after approval. Skip absent rules. Preserve the custom cluster network and recovery access. Inspect and remove one reviewed rule at a time. Use the GCP project owning the default network; stop if the network URL differs from the reviewed URL.

```bash
gcloud compute firewall-rules describe "$RULE" --project "$P" --format='yaml(name,network,direction,sourceRanges,targetTags,allowed)'
# After review, with RULE set to default-allow-ssh or default-allow-rdp:
gcloud compute firewall-rules delete "$RULE" --project "$P"
```

### Transfer administration to the customer

The customer operates the installation after handoff. Before removing access, have a customer administrator and a separate customer recovery operator verify they can administer the cluster from approved customer networks. Keep those sessions available and repeat the checks from fresh sessions after the handoff.

Remove the vendor IP from the control-plane authorized networks using the customer-only list above. Check the effective list for broader CIDRs that would still admit that IP. Remove vendor principals from administrative IAM bindings, groups, service-account impersonation grants, Kubernetes RBAC bindings and VPN access. Inspect inherited grants with the customer organization or folder administrator. Remove both unconditional and conditional grants using the exact binding recorded in the inventory. Do not issue a time-boxed replacement grant.

Keep DNS-based control-plane access disabled unless the customer uses it for its own administration. If enabled for the customer, verify effective IAM excludes vendor principals, including through groups or impersonation. The customer records the final authorized networks, effective access review and successful recovery check before closing the handoff.

## Rotate secret consumers

The preflight lists Secret Manager and Kubernetes Secret names and common PodSpec consumers in one namespace. Repeat per namespace; also inventory ExternalSecret source/target names, CSI SecretProviderClass references, ServiceAccount pull secrets and application-side Secret Manager reads. Keep identifiers in the operator's private receipt. First issue an overlapping upstream credential, update its Secret Manager version and verify the sync controller has observed it. Then roll controllers one at a time, reschedule Jobs at their normal boundary, and verify readiness and authenticated application traffic before revoking the old version. Coordinate database roles, signing keys and encryption keys with their documented rotation protocol; a pod restart alone cannot migrate stored ciphertext or validate existing sessions.
