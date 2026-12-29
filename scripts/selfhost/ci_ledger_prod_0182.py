"""Fixed production 0182 preflight check. No caller-supplied policy."""
import sys

from ci_ledger_prod_0181 import PREFLIGHT_0182, main


if __name__ == "__main__":
    sys.exit(main(PREFLIGHT_0182))
