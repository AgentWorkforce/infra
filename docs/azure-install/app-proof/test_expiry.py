import subprocess
import unittest
from pathlib import Path


class ExpiryTest(unittest.TestCase):
    def test_retry_calendar_and_boot_dependencies(self):
        script = Path(__file__).with_name("install-app-guard.sh").read_text()
        self.assertIn("Requires=azure-broker-hydrate.service", script)
        self.assertIn("After=network-online.target azure-broker-hydrate.service", script)
        self.assertIn("Persistent=true", script)
        calendar = next(line for line in script.splitlines() if line.startswith("$(for offset"))
        shell = calendar[2:-1]
        result = subprocess.check_output(["bash", "-ec", "start=1800000000\n"+shell], text=True)
        epochs = [int(subprocess.check_output(["date","-d",line.split("=",1)[1],"+%s"]))
                  for line in result.splitlines()]
        self.assertEqual(epochs, list(range(1800021600,1800028801,600)))
        self.assertIn("NextElapseUSecRealtime", script)
