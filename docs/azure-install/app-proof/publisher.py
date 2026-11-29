"""Proof-only session publication Deployment, before receiver wiring."""
import re


def deployment(contract):
    cfg = contract.get("publisher")
    if not isinstance(cfg, dict) or set(cfg) != {"servicesImage", "compiledGeneration", "caSha256"}:
        raise ValueError("expected pinned publisher inputs")
    for field in ("compiledGeneration", "caSha256"):
        if not isinstance(cfg[field], str) or not re.fullmatch("[0-9a-f]{64}", cfg[field]):
            raise ValueError("invalid publisher generation or CA digest")
    labels = {"app.kubernetes.io/name": "session-publication",
              "agentrelay.com/proof-run": contract["run"]}
    env = {
        "SERVICE": "session-publication", "HOOPDB_DB_MODE": "selfhosted",
        "INGEST_PUBLISH_DATABASE_URL_FILE": "/run/publisher-db/database-url",
        "SESSION_POSTGRES_TLS_PROFILE": "custom-ca", "SESSION_POSTGRES_CA_FILE": "/run/publisher-ca/ca.crt",
        "SESSION_POSTGRES_CA_SHA256": cfg["caSha256"],
        "INGEST_PUBLICATION_TARGET": "portable", "INGEST_PUBLISH_ENABLED": "true",
        "INGEST_PUBLISH_EXPECT_GENERATION": cfg["compiledGeneration"],
        "LOCKER_PROVIDER": "azure", "LOCKER_REGION": "eastus2",
        "LOCKER_BUCKET": contract["container"], "LOCKER_AZURE_ACCOUNT": contract["account"],
        "INGEST_PUBLISH_AZURE_ACCOUNT": contract["account"], "INGEST_PUBLISH_AZURE_CONTAINER": contract["container"],
        "INGEST_PUBLISH_AZURE_AUTH": "sas-socket", "INGEST_PUBLISH_AZURE_SAS_SOCKET": "/lease/socket/lease.sock",
    }
    volumes = [
        {"name":"publisher-db", "secret":{"secretName":"agent-relay-ingest-edge-runtime",
          "defaultMode":0o440, "items":[{"key":"database-url","path":"database-url"}]}},
        {"name":"publisher-ca", "configMap":{"name":"postgres-ca","items":[{"key":"ca.crt","path":"ca.crt"}]}},
    ]
    app = dict(name="publisher", image=cfg["servicesImage"], env=[dict(name=k,value=v) for k,v in env.items()],
               ports=[dict(name="health",containerPort=8081)],
               livenessProbe={"httpGet":{"port":8081,"path":"/healthz"}},
               readinessProbe={"httpGet":{"port":8081,"path":"/readyz"}},
               resources={"requests":{"cpu":"100m","memory":"256Mi"},"limits":{"cpu":"1","memory":"512Mi"}},
               volumeMounts=[dict(name=v["name"],mountPath="/run/"+v["name"],readOnly=True) for v in volumes])
    return dict(apiVersion="apps/v1",kind="Deployment",metadata={"name":"session-publication"},
                spec=dict(replicas=1,strategy={"type":"Recreate"},selector={"matchLabels":labels},
                          template={"metadata":{"labels":dict(labels)},"spec":{"containers":[app],"volumes":volumes,
                            "nodeSelector":{"kubernetes.io/arch":"amd64"},
                            "securityContext":{"seccompProfile":{"type":"RuntimeDefault"}}}}))
