"""Fixed post-migration entry point. No caller-supplied policy."""
import sys

from ci_ledger_prod_0181 import APPLIED, main


if __name__ == "__main__":
    sys.exit(main(APPLIED))
