"""Scale one bench run down: every node group of its EKS cluster to 0, both RDS instances stopped.

Each action runs on its own, so one failure never skips another. Any action that did not reach
its target state raises at the end: SNS and EventBridge Scheduler then retry the invocation, and
the failure stays visible in the function's logs and metrics. A database already stopping or
stopped counts as done; any other state it refuses to stop from is a failure.
"""
import os

import boto3

DONE_STATES = {"stopping", "stopped"}


def scale_down(name, eks, rds):
    failures = []
    try:
        groups = eks.list_nodegroups(clusterName=name).get("nodegroups", [])
    except Exception as error:  # noqa: BLE001 - recorded and raised below
        failures.append(f"eks list {name}: {error}")
        groups = []
    for group in groups:
        try:
            eks.update_nodegroup_config(
                clusterName=name,
                nodegroupName=group,
                scalingConfig={"minSize": 0, "desiredSize": 0, "maxSize": 1},
            )
        except Exception as error:  # noqa: BLE001
            failures.append(f"nodegroup {group}: {error}")
    for arm in ("pg", "actors"):
        db = f"{name}-{arm}"
        try:
            rds.stop_db_instance(DBInstanceIdentifier=db)
        except rds.exceptions.DBInstanceNotFoundFault:
            pass
        except rds.exceptions.InvalidDBInstanceStateFault as error:
            state = db_state(rds, db)
            if state not in DONE_STATES:
                failures.append(f"rds {db} ({state}): {error}")
        except Exception as error:  # noqa: BLE001
            failures.append(f"rds {db}: {error}")
    return failures


def db_state(rds, db):
    try:
        return rds.describe_db_instances(DBInstanceIdentifier=db)["DBInstances"][0]["DBInstanceStatus"]
    except Exception as error:  # noqa: BLE001
        return f"unknown: {error}"


def handler(event, context):
    name, region = os.environ["BENCH_NAME"], os.environ["AWS_REGION"]
    failures = scale_down(name, boto3.client("eks", region), boto3.client("rds", region))
    if failures:
        raise RuntimeError(f"cost backstop for {name} incomplete: " + "; ".join(failures))
    print(f"cost backstop fired for {name}: node groups at 0, databases stopping or stopped")
