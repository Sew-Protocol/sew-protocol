# DR v3 economic qualification

Status: **pending; not an economic acceptance or deployment approval**.

This note records the current contract assumptions and the minimum analysis
needed before enabling `ResolverStakingModule` and `ResolverSlashingModule` in a
Monad deployment. The economics were first assessed against
`Sew-Protocol/sew-protocol@f8744c438c0e976de281b703ab062157894a01ac`; the
realized-slash accounting correction is in the newer DR v3 candidate branch.

## Mixed stablecoin and SEW bond

For the Monad Testnet DR v3 candidate, the selected policy is stablecoin-only
collateral. `ResolverStakingModule` now accepts an immutable constructor flag:
when enabled, any nonzero SEW balance in a bond causes a revert and the module
reports a 100% stable / 0% SEW limit. Deployments that set the flag to false
retain the existing 80/20 mixed-bond behavior. The testnet deployment profile
must set it to true; the flag cannot be changed after deployment.

The stable-only setting removes the fixed-SEW-price and SEW-haircut assumptions
from resolver collateral valuation, but it does not remove stablecoin depeg,
pause, blacklist, or issuer-admin risks. It also does not make the candidate
eligible until the new constructor is present in the source-bound artifact and
the deployment observer confirms the flag and both policy getters. The
4-times effective-bond exposure ceiling and $2,000 per L0 case ceiling are
retained only as Monad Testnet rehearsal limits; they are not production risk
acceptance.

`ResolverStakingModule.stakeWithMix` values stablecoin at par and SEW at a
fixed `$1`, then applies a 50% SEW haircut. The accepted composition requires
at least 80% stable value and at most 20% haircut-adjusted SEW value. The price
is a constant, not a market observation. `getMaxEscrowPerCase` allows exposure
up to four times the cached effective bond, and the DRM locks one quarter of
the USD-normalized escrow exposure.

At the composition boundary, let `E` be the cached effective bond, `s` the
stablecoin's actual USD price, and `p` SEW's actual USD price relative to the
contract's `$1` assumption. The corresponding raw token value is approximately
`E × (0.8s + 0.4p)`. This is a stress calculation, not an oracle-backed
on-chain value; it excludes liquidation costs, liquidity, market impact, and
price correlation.

| Stable price `s` | SEW price `p` | Raw asset value / cached `E` |
| ---: | ---: | ---: |
| $1.00 | $1.00 | 120% |
| $1.00 | $0.75 | 110% |
| $1.00 | $0.50 | 100% |
| $1.00 | $0.25 | 90% |
| $1.00 | $0.00 | 80% |
| $0.90 | $0.00 | 72% |

At the four-times exposure ceiling, the nominal assignment lock equals the
cached bond. A 75% SEW price decline leaves roughly 90% of that nominal lock
backed when the stablecoin remains at par; a worthless SEW balance leaves 80%.
The escrow exposure itself can still be four times the nominal resolver bond.
These bounds depend on an exact-boundary composition; a more stable-heavy bond
has a different result.

Before acceptance, the economic reviewer and protocol owner must set the
maximum supported exposure, price-shock horizon, minimum collateral coverage,
and stablecoin depeg assumption. Qualification must include boundary and
adversarial cases for composition, price shocks, concurrent assignments,
slash waterfall, fees, and withdrawal/unbond timing. The policy must also say
whether the fixed-price model is intentionally a conservative testnet policy or
whether valuation must use an independently qualified price source. A testnet
token label alone does not answer this question.

## Vindication receivable

`ResolverSlashingModule.restoreReversalSlashOnVindication` records a USD-18
receivable for a vindicated resolver after the slash proceeds have already
been distributed. `ResolverStakingModule.recordVindicationReceivable` only
increments `vindicationReceivableUSD`; it does not receive assets, restore
bonded balances, or provide a redemption function. The receivable is correctly
excluded from capacity and withdrawals, but remains an unfunded protocol
liability with no completion path.

The slashing contract enforces this limitation: its Timelock may set the
reversal rate to zero, but any nonzero value reverts with
`ReversalSlashingRequiresFundedRedemption`. Deployment readback of zero is
still required, and the rate cannot be enabled later through governance alone.
Enabling it requires a new contract implementation with a funded redemption
path and independent qualification.

The DR v3 candidate branch also closes a related accounting mismatch: a
reversal slash can request more than the resolver's unlocked assignment and
senior coverage can supply. The slash event now records the realized waterfall
amount, and vindication credits are bounded to that amount. The regression
`test_reversalVindicationReceivableUsesRealizedWaterfallAmount` covers a
resolver whose other assignment locks most of its bond. This code correction
does not fund the resulting receivable. The reviewed 0.3.3 bundle predates the
Timelock setter guard; export the corrected source as 0.3.4 and independently
qualify its new root before deployment use.

Before enabling reversal slashing, define and implement:

1. The funded source and maximum liability (for example, an explicitly
   designated reserve, subject to its own solvency policy).
2. The redemption asset and unit conversion. USD-18 accounting cannot be
   credited directly as six-decimal stablecoin units. Any par assumption,
   oracle, rounding rule, and supported-token restriction must be explicit.
3. Whether redemption restores withdrawable assets, bonded stake, or a
   separately claimable amount. Only actually received assets may increase
   custody-backed stake or capacity.
4. A single-use, resolver-bound claim that decrements the receivable only
   atomically with verified funding and transfer.

Qualification must cover partial and full funding, insufficient reserve,
rounding, stablecoin depeg, transfer failure, repeated claims, mixed-token
slash outcomes, and competing reserve claims. Until a funded policy and
implementation pass those checks, reversal vindication creates a recorded
liability but must not be described as restored stake or a redeemable claim.

## Deployment consequence

The local DR v3 rehearsal proves deployment wiring and role handoff only. It
does not qualify these economics. Keep DR v3 deployment blocked until this
analysis is qualified against the selected stable-only testnet policy, the
funded receivable path is implemented and tested, and independent review
accepts the exact source and artifact candidate.
