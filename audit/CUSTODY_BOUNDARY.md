# Custody boundary

**Branch:** `test`  
**Current baseline:** `587c2fa`  
**Strip commit:** `83fb5b03a1678f1b42fe179ac5940b434850294a`  
**Baseline commit before this strip:** `a5ede1c3b09be96674c1be2a1eec63d7f6d86501`  
**Live network matching:** out of scope for this audit lock.

## What a custody vault guarantees with modules absent

A vault created by `VaultFactory.createCustodyVault` is initialized with a zero epoch controller and zero rewards pool.

- Anyone can deposit after the factory owner approves the vault.
- Depositors can redeem immediately. There is no epoch lock.
- Queue, `withdrawQueued*`, and other epoch entrypoints fail closed until modules are attached.
- `onEpochClose` is a no-op.
- Reward credit, if used, requires the claimed tokens to already sit in the vault above accounted buckets.

## Reward callers

`onRewardsReceived` (streaming) and `onRewardsReceivedImmediate` (credit NAV at receipt) accept:

- `rewardsPool`
- `epochManager`
- a pool registered through `joinUniverse` / sleeve bind

Both paths revert `Vault__RewardNotReceived` when the vault did not receive at least the claimed amount. Installing a new manager or sleeve pool does not bypass that receipt check.

GV3 `RewardsPool` and `EpochManager` keep calling streaming `onRewardsReceived`. Callers that want immediate NAV credit use `onRewardsReceivedImmediate`.

## Owner and factory powers kept for this audit

- Vault owner `withdrawReserve` can remove remaining unvested `rewardsReserve` after crystallization. It cannot take LP principal through an unbacked reward claim.
- Factory owner `transferVaultOwnership` can reassign vault ownership. The vault accepts that call from the factory.
- Beacon owner `upgradeTo` upgrades every vault.
- Vault owner `rescueToken` can recover a foreign ERC-20 and refuses the vault asset.
- Vault owner `attachGv3Modules` binds controller and pool once on a custody vault.
- Factory owner `attachGv3Modules` binds the home GV3 stack once on a factory deployed with zero module addresses. Integrated `createVault` and epoch registration stay unavailable until then.

## Retiring a custody vs integrated vault

Custody vaults retire with LP redeem + factory `removeVault` (no epoch deregister). Integrated and universe vaults require the full epoch/payout ordering in `docs/launch/VAULT_RETIRE_RUNBOOK.md` and, for a whole seam, `docs/launch/STACK_RETIRE_RUNBOOK.md`.

## Still outside the custody promise

- Ranking, oracle, and risk payout
- `VaultStaking` balances
- Permissionless `FeeRouter.distribute`
- Unused factory `feeRouter` storage
