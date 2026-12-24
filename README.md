# GV3 Vault (standalone)

MIT-licensed beacon ERC-4626 vault: custody-first deploy, receipt-checked rewards, optional GV3 epoch integration.

**Export baseline:** monorepo commit `3b4b52692fa67e7d07eec800acb6553456a80d8c` (see `EXPORT_FROM.md`).

## Audit scope

Solidity under `contracts/` **except**:

- `contracts/mocks/` — test doubles
- `contracts/__integration__/` — protocol fixtures compiled only so this repo’s tests can run standalone (not part of the vault product promise)

See `audit/CUSTODY_BOUNDARY.md` and `audit/DEPLOYMENT_SNAPSHOT.md`.

## VaultFactory and GV3

This repo ships the **full** `VaultFactory` (custody create, integrated `createVault`, universe registry hooks). For a **custody-only** launch:

1. Deploy the factory with **zero** `epochController` and `rewardsPool`.
2. Call `createCustodyVault`, then `approveVault`.
3. LPs deposit/redeem with no epoch modules on the vault.

To use integrated `createVault` / epoch registration later, the factory owner calls **`attachGv3Modules(controller, pool)` once**, then wires `EpochController.setAuthorizedFactory(factory)`.

You do **not** need a separate “minimal factory” contract; integrated APIs stay available but fail closed until modules are attached.

## Quickstart

```bash
npm ci
npm run compile
npm test
```

## Deploy (local Hardhat)

Use `scripts/lib/deployVaultBeacon.ts`:

- `deployCustodyVaultFactoryWithBeacon()` — no GV3 at factory deploy
- `deployVaultFactoryWithBeacon(controller, pool)` — integrated stack

## License

MIT — see [LICENSE](LICENSE).