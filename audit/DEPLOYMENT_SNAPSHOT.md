# Local bytecode snapshot

**Branch:** `test`  
**Git HEAD at snapshot:** rebaseline row hashes when `vault-bytecode-snapshot.test.ts` fails after intentional contract edits.  
**Network:** local Hardhat artifacts only. No live Sepolia address book is committed here.  
**Secrets:** none.

Hashes are SHA-256 of `deployedBytecode` from merged root artifacts. `VaultFactory` supports zero modules at deploy plus one-time `attachGv3Modules`.

| Artifact | Bytes | SHA-256 |
|---|---:|---|
| `Vault` | 20488 | `3082038a06a12ae3574284d7dfc8e7d064b2f165cd3a689259da926b5f399dbf` |
| `VaultSleeveModule` | 23987 | `1e4b00b5ad8785ddf3296b553ed07b326f5250d9532c25a14637db2b3fc344cd` |
| `VaultFactory` | 24195 | `944b8531bbeaef61ae94c28dca5310053db86fc114ba6300f0980e27a7b90954` |
| `VaultBeacon` | 796 | `41dc30bab472f10626027fb4e1a311a70a930a9c970319f58b6e8ccf77b478e2` |
| `VaultLogic` | 21352 | `ef519e49e016b3373744ad4286ea0556b9e217e8f8d428857603b73bc8be93be` |
| `VaultSleeveLogic` | 15200 | `84a44a464dacac511398a32c7eeffe442804a372f89bfc922a5de3c903b80ae3` |
| `VaultFeeLogic` | 7230 | `5d22fe1b69c9a68e61916c65ed1840e646c3694c4ee5622c62f6d71423fd3c77` |

`packages/contracts-vault/test/vault-bytecode-snapshot.test.ts` locks these hashes. Live Sepolia matching is out of scope.
