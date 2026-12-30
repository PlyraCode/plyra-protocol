# Plyra protocol

The contracts in scope for Plyra's bug bounty on Immunefi: the vault (ForgeVaultV2, its factory and the loss waterfall) and PortfolioSeal. Solidity 0.8.27, Foundry, OpenZeppelin Contracts at `45f032d1`.

## The code Hexens audited, and the fixes since

Every file under `src/` and `test/`, and `foundry.toml`, `remappings.txt`, `.gitmodules` and `.gitignore`, is byte for byte the file at commit `76ca306d`, the commit Hexens' final report names, except the two files below that changed since. `ForgeVaultV2.sol` changed to fix two reports made through this program. `TRUST.md` changed with those fixes and was then rewritten to state in full what the contracts do, with no contract change. The libraries are pinned to the same commits. New since the audit: this README, `script/DeployLocal.s.sol` and its test, `test/script/DeployLocal.t.sol`, the regressions for the fixes, `test/forge/v2/ForgeVaultV2Bounty.t.sol`, and four files of tests for behaviour `TRUST.md` describes, in `test/forge/v2/`: `ExitHuntSeniorShortfall.t.sol`, `SeniorShortfallAfterLift.t.sol`, `ReportRealizesDueLoss.t.sol` and `ExitWindowsAcrossReports.t.sol`. Check any file with `git hash-object <file>`:

| Git blob | File |
|---|---|
| `43cb42af779bbc5a8e5fc271f2827fda32176e99` | `src/forge/ForgeVaultV2.sol` (audited: `13e4c8bf402f6e4e300012c2cfa94992bea9f8e7`) |
| `fc254187cb43818fedf77b75924ecaaf2fe21b28` | `src/forge/ForgeFactoryV2.sol` |
| `ec5392861b28b01b96bb91d135b02b8beb289662` | `src/libraries/WaterfallDistributor.sol` |
| `bf89727baf16897d648492bbb163635823a8c5c9` | `src/libraries/MeridianMath.sol` |
| `2df57ce2eda0da154a9d3e407898f62fa0015f92` | `src/forge/interfaces/IPortfolioSealLike.sol` |
| `47dfc6ac170ddd5fc56c9292240ae79f061c14e6` | `src/attest/PortfolioSeal.sol` |
| `7a24ddf7f7c8c6869ffe42ce981121bed1cc1193` | `src/attest/IPortfolioSeal.sol` |
| `5fd05f69926cb70649e3024dd49341af55fbffa8` | `src/forge/TRUST.md` (audited: `32260b7a20195128bd658a99ae50f39e5f2ec51b`) |

## Build and test

```
git clone --recurse-submodules https://github.com/PlyraCode/plyra-protocol
cd plyra-protocol
forge build
forge test
```

251 tests: unit, fuzz, stateful invariants in four configurations, gas and size checks at the pool size limit, a cross-language Merkle vector (`test/attest/fixtures/seal-v2.json`, synthetic), one regression test per finding Hexens fixed (`test/forge/v2/ForgeVaultV2Hexens.t.sol`), one per bounty fix (`test/forge/v2/ForgeVaultV2Bounty.t.sol`), the held-cash order (`test/forge/v2/HeldCashAfterCoupons.t.sol` and its random-history test), tests of behaviour `TRUST.md` describes and the deploy script's own tests.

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

Fixed after reports through this program, so not eligible again:

- **A tranche's last share leaving during a gathered loss** left that loss's share as NAV with no shares, frozen if the loss was later vetoed or recovered. The last share now stays until the loss is written down, vetoed or recovered.
- **`withdrawable()` in an Active pool with a tranche short of its allocation** let the tranches together release more than the idle cash. Each tranche now also locks the capital that falls on it when another is short.

Described in `TRUST.md` at this commit, so expected behaviour and not eligible:

- **Exit windows over several periods.** Each draw, return, report or end of a loss opens a new window that shares the idle cash again among a tranche's holders. A holder who withdraws in every window takes more of it than one who does not or cannot, a blocked holder included, and leaves more of a later loss with them.
- **When a report lands.** A report that lands before a pending loss's timelock ends and the same report landing after give different coupons, held cash, write-downs and status. Anyone holding the report, or calling `realizeLoss`, can choose.
- **Which period capital counts in.** A coupon counts the most capital out from the end of the last report's day to the moment this report is submitted, so draws, returns and write-offs between a report's day and its submission count as `TRUST.md` says.
- **The loss floor** is checked when a report lands and when a pending loss ends, not when capital comes back.
- **A tranche's last share** stays while the tranche carries part of a gathered loss, and holds what earlier leavers paid toward it.
- **Rounding** of a holder's exit allowance to a whole share, and of a coupon to whole basis points per period.
- **The roles' powers** as `TRUST.md` lists them: the publisher's figures, dates, cancellations and pool creation, the institution, the factory owner and the originator.
- **Exits ahead of a report.** A junior holder can withdraw idle cash up to its ordinary limit before a report with a delinquency or a default lands, and the loss is then written down against the NAV that is left. A holder who leaves before a report gets none of that period's coupon. Equity leaving before a loss can put that loss under the default line.
- **Few shares and single units.** The window fraction is counted in whole shares of the tranche. A single unit of equity can take a whole recovery once every holder with a claim on it has left. A holder who never leaves can keep a pool from closing.
- **Vetoes.** A recovery reported after a veto is treated like any other recovery, not as that loss's capital coming back. A report cannot change a pending loss's id or deadline.
- **Deposits and draws.** Deposits end at the first draw, so an emptied tranche stays empty. A draw or deposit over its limit is refused whole. The draw limit counts each tranche's whole NAV, before a loss gathered under the floor comes off.
- **Very large pools.** A payment below one unit for every 10^18 of a tranche's shares is not collected or credited.

## Report a bug

Through Plyra's bug bounty program on Immunefi.
