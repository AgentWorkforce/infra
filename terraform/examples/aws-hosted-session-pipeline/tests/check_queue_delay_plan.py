"""Check the rendered queue update against mocked state on both CI engines."""

from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT.parents[1] / "scripts"))
from golden_plan import plans, require


def main(engine):
    plan = plans(ROOT, engine, "tests/hosted.tftest.hcl")["indexer_queue_delay_plan"]
    changes = [row for row in plan["resource_changes"] if row["change"]["actions"] != ["no-op"]]
    address = "module.pipeline.aws_sqs_queue.events"
    require(
        [(row["address"], row["change"]["actions"]) for row in changes] == [(address, ["update"])],
        "expected only an in-place session-events queue update",
    )
    change = changes[0]["change"]
    before, after = change["before"], change["after"]
    require(before["delay_seconds"] == 30 and after["delay_seconds"] == 10, "expected queue delay 30 -> 10")
    require({**before, "delay_seconds": 10} == after, "unexpected change beyond delay_seconds")
    print("Mock queue plan: one in-place delay_seconds update, 30 -> 10")


if __name__ == "__main__":
    main(sys.argv[1])
