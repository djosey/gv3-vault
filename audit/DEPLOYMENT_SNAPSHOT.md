# Local bytecode snapshot

**Branch:** `test`  
**Git HEAD at snapshot:** rebaseline row hashes when `vault-bytecode-snapshot.test.ts` fails after intentional contract edits.  
**Network:** local Hardhat artifacts only. No live Sepolia address book is committed here.  
**Secrets:** none.

Hashes are SHA-256 of `deployedBytecode` from merged root artifacts. `VaultFactory` supports zero modules at deploy plus one-time `attachGv3Modules`.

| Artifact | Bytes | SHA-256 |
|---|---:|---|
| `Vault` | 20488 | `93cdcde30ae55788037aeb3571e338cc1cd3e5b81edc8203adb4d10f2b4a49ed` |
| `VaultSleeveModule` | 23987 | `8a0b087e7c708a6000b83f98c82d28a86ceb7467d8f6960fa9e203e577b1e669` |
| `VaultFactory` | 24396 | `2db16f18571f3a1a847eaebe0d98b82bac0fa7e004e2a4236728882e6990b703` |
| `VaultBeacon` | 796 | `41dc30bab472f10626027fb4e1a311a70a930a9c970319f58b6e8ccf77b478e2` |
| `VaultLogic` | 21352 | `ef519e49e016b3373744ad4286ea0556b9e217e8f8d428857603b73bc8be93be` |
| `VaultSleeveLogic` | 15200 | `84a44a464dacac511398a32c7eeffe442804a372f89bfc922a5de3c903b80ae3` |
| `VaultFeeLogic` | 7230 | `5d22fe1b69c9a68e61916c65ed1840e646c3694c4ee5622c62f6d71423fd3c77` |

`packages/contracts-vault/test/vault-bytecode-snapshot.test.ts` locks these hashes. Live Sepolia matching is out of scope.
