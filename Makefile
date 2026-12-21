# All targets run locally against a fork or in-memory EVM; none broadcasts.
FORK_RPC ?= https://ethereum-rpc.publicnode.com

.PHONY: build test test-fork test-all sizes

build:
	forge build

# Unit, fuzz and invariant tests (fork tests report as skipped).
test:
	forge test

# Mainnet fork tests against the live wPOND wrapper and deBridgeGate (read-only fork).
test-fork:
	forge test --match-contract WarpRouterForkTest --fork-url $(FORK_RPC) -vv

test-all: test test-fork

sizes:
	forge build --sizes
