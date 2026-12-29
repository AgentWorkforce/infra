"""Fixed production 0182 applied check. No caller-supplied policy."""
import sys

from ci_ledger_prod_0181 import APPLIED_0182, main


if __name__ == "__main__":
    sys.exit(main(APPLIED_0182))
