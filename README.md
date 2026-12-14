# Plyra protocol

The contracts in scope for Plyra's bug bounty on Immunefi: the vault (ForgeVaultV2, its factory and the loss waterfall) and PortfolioSeal. Solidity 0.8.27, Foundry, OpenZeppelin Contracts at `45f032d1`.

## Same code Hexens audited

Every file under `src/` and `test/`, and `foundry.toml`, `remappings.txt`, `.gitmodules` and `.gitignore`, is byte for byte the file at commit `76ca306d`, the commit Hexens' final report names, and the libraries are pinned to the same commits. Three files are new: this README, `script/DeployLocal.s.sol` and its test, `test/script/DeployLocal.t.sol`. Check any file with `git hash-object <file>`:

| Git blob | File |
|---|---|
| `13e4c8bf402f6e4e300012c2cfa94992bea9f8e7` | `src/forge/ForgeVaultV2.sol` |
| `fc254187cb43818fedf77b75924ecaaf2fe21b28` | `src/forge/ForgeFactoryV2.sol` |
| `ec5392861b28b01b96bb91d135b02b8beb289662` | `src/libraries/WaterfallDistributor.sol` |
| `bf89727baf16897d648492bbb163635823a8c5c9` | `src/libraries/MeridianMath.sol` |
| `2df57ce2eda0da154a9d3e407898f62fa0015f92` | `src/forge/interfaces/IPortfolioSealLike.sol` |
| `47dfc6ac170ddd5fc56c9292240ae79f061c14e6` | `src/attest/PortfolioSeal.sol` |
| `7a24ddf7f7c8c6869ffe42ce981121bed1cc1193` | `src/attest/IPortfolioSeal.sol` |
| `32260b7a20195128bd658a99ae50f39e5f2ec51b` | `src/forge/TRUST.md` |

## Build and test

```
git clone --recurse-submodules https://github.com/PlyraCode/plyra-protocol
cd plyra-protocol
forge build
forge test
```

237 tests: unit, fuzz, stateful invariants in four configurations, gas and size checks at the pool size limit, a cross-language Merkle vector (`test/attest/fixtures/seal-v2.json`, synthetic), one regression test per finding Hexens fixed (`test/forge/v2/ForgeVaultV2Hexens.t.sol`) and the deploy script's own tests.

`ForgeVaultV2.sol` and `ForgeFactoryV2.sol` compile through the IR pipeline (`foundry.toml`), because the pool's creation code sits in `ForgeVaultV2Deployer`'s runtime, under the 24,576-byte limit.

## Deploy locally with the production settings

```
anvil
forge script script/DeployLocal.s.sol --rpc-url http://127.0.0.1:8545 --broadcast
```

`script/DeployLocal.s.sol` deploys PortfolioSeal and ForgeFactoryV2 the way production does: a 6-decimal USD stablecoin as the asset (TestDollar locally), a protocol fee of 0 bps, a minimum loss timelock of one day, the guardian and the treasury set to the owner, and the factory handed to the owner by its two-step transfer so the deployer keeps no role. In production the owner is a Safe multisig; locally anvil's second account stands in for it. The script runs only on anvil's chain ID.

## In scope

| File | Role |
|---|---|
| `src/forge/ForgeVaultV2.sol` | Three-tranche credit pool (senior, mezzanine, equity). Loans proven against the seal when the factory creates the pool; EIP-712 performance reports bound to the pool's loans; principal back to cash, interest through the waterfall with coupon arrears; timelocked junior-first loss write-downs with a guardian veto; recoveries restoring NAV senior first; pro-rata NAV withdrawals, sequential in a default |
| `src/forge/ForgeFactoryV2.sol` | Deploys pools from a sealed portfolio for the owner or the tenant's publisher (with `ForgeVaultV2Deployer`); checks pool terms; holds a loan to one pool; sets asset, guardian, treasury, protocol fee and minimum loss timelock |
| `src/forge/interfaces/IPortfolioSealLike.sol` | The seal reads a pool depends on |
| `src/libraries/WaterfallDistributor.sol` | Waterfall distribution with arrears and per-share accounting |
| `src/libraries/MeridianMath.sol` | WAD fixed-point math |
| `src/attest/PortfolioSeal.sol` | Per-tenant nightly record: a loan-book Merkle root, a receipts Merkle root, a figures digest and a code hash; publisher and institution roles; proof verification. Deployed at `0x156102CBe1DEA177cF2c5C68CaE5B7837d5C46f3`, source verified |

Test support, not in scope: `src/mocks/MockPortfolioSeal.sol`, `src/forge/TestDollar.sol`, `script/` and `test/`.

The vault itself has no owner or admin. The trusted roles are the factory owner, each pool's originator, each pool's guardian, and each tenant's publisher and institution keys on the seal. The treasury only receives fees. What each role can do, and the behavior that is expected by design, is in [`src/forge/TRUST.md`](src/forge/TRUST.md).

## Known issues

From Hexens' audit, acknowledged and not eligible for a reward:

- **PLYRA1-3:** idle cash is a tranche's first-loss cushion. Documented in `TRUST.md`.
- **PLYRA1-10:** the call is kept to protect any future version that credits yield before a deposit. Commented in the code.

## Report a bug

Through Plyra's bug bounty program on Immunefi.
