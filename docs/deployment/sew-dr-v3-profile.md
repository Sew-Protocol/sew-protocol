# Sew DR v3 deployment profile

**Profile:** `sew-dr-v3`

**Artifact package:** `@sew/deployables@0.3.4` (candidate; source guard added, export pending)
**Target:** Monad Testnet, chain ID 10143
**Status:** prepared artifact profile; **deployment blocked and non-executable**

This profile combines the Full Appeal graph with `ResolverStakingModule`,
`ResolverSlashingModule`, and `InsurancePoolVault`. It is a separate artifact
and qualification boundary from `sew-full-appeal`. It does not include Kleros,
yield custody, or PRF adjudication. The artifact allowlist contains 23
contracts; `BondValuationLibrary` is an internal library compiled into its
consumer and is not a standalone deployment.

## Reuse existing governance and tokens

The profile does not propose a second governance stack or a new SEW token.
It carries the TimelockController artifact for reproducible ABI/build identity,
but deployment must bind the approved Timelock and SEW token already present
on the target chain. The current profile has no Monad addresses or runtime
hashes for those dependencies, and no stable token address is selected. Do not
reuse a Base Sepolia contract address as though it were a Monad deployment.
Bind each target-chain address, runtime code hash, token decimals, and chain ID
before generating an executable plan.

## Included graph

- Sew escrow creation, dispute, settlement, and withdrawal through `EscrowVault`.
- Internal resolver appeals and BondLedger-backed appeal-bond custody.
- `ResolverStakingModule` for resolver exposure and stake lifecycle.
- `ResolverSlashingModule` for slash proposals, appeal handling, and disposition.
- `InsurancePoolVault` for slash-funded insurance balances.
- The DRM governance facet and its currently approved runtime/selector pins.
- All linked Sew Core libraries, registries, policies, token/bond registries,
  and the governance artifact identities in the allowlist.

## Bootstrap and authority handoff

The deployment runner must execute and then read back the complete graph before
marking the profile active:

1. Deploy the escrow support contracts and the BondLedger, insurance pool,
   staking module, slashing module, incentive facade, DRM facet, DRM, and vault
   in dependency order. Constructor inputs must use the resolved target-chain
   tokens and existing Timelock authority.
2. Configure the incentive facade to use the DRM and authorize that facade in
   BondLedger.
3. Configure the staking module with the DRM and slashing module. This grants
   the module roles used for assignment locks and slashing callbacks.
4. Grant the DRM its resolution-module role in the slasher, and grant the
   slasher its role in the staking module and insurance vault.
5. Through the DRM admin facet, set the staking and slashing modules. The
   slashing setter rejects rotation during active disputes and while the old
   module reports pending slash operations.
6. Register the vault with the DRM, incentive facade, BondCollector, and module
   snapshot registry. Configure the intended resolver set, bond token registry,
   dispute policy, and zero yield/external-arbitration modules.
7. Grant the existing Timelock the lasting administration roles, verify the
   authority matrix, then remove temporary deployer privileges.
8. Read back every assertion in
   `config/sew-dr-v3-capabilities.json`, including all module links, role grants,
   vault snapshots, token identities, and disabled capabilities. Hash the full
   runtime configuration and retain the canonical receipts before activation.

This sequence is not yet a broadcast gate. A read-only configuration observer
has been committed in the companion `protocol-deployments` workspace
(`257a187ae2d9a4e44208092de3d24108c1b4d868`); it verifies live deployed state
and emits a source- and block-bound root. It has only been rehearsed against
local Anvil so far. The observer is not yet merged into the deployment
broadcast path, and no Monad candidate has been observed.

## Economic and security blockers

The profile is not approved for real-value use or deployment rehearsal until
the following are resolved and independently reviewed:

- **Collateral policy:** Monad Testnet DR v3 selects 100% approved stablecoin
  and 0% SEW collateral. The stable-only constructor mode is implemented in
  source but awaits source-bound artifact rebuild and independent review. The
  existing 80/20 mixed-collateral mode remains available to deployments that
  explicitly select it; it is not accepted for this profile. Test fixtures do
  not establish stablecoin solvency or issuer behavior.
- **Vindication receivable:** vindication accounting is a non-redeemable
  receivable. There is no identified treasury source or funded redemption
  path. The slashing contract now rejects every nonzero reversal-slash rate
  with `ReversalSlashingRequiresFundedRedemption`; a Timelock readback of zero
  remains required. Re-enabling reversal slashing requires a new contract
  implementation with a funded redemption path and independent qualification.
  Do not count the current receivable as withdrawable or custody-backed stake.
- **Slash and stake lifecycle:** independently qualify assignment locks,
  escalation/replacement, slash appeals, cancellation, vindication, terminal
  unlock, and competing withdrawals across multiple workflows and resolvers.
- **External identity and runtime qualification:** bind the target-chain
  Timelock, SEW token, stable token, all contract runtime hashes, selectable
  resolution configs, authority matrix, staking/slashing parameters, and vault
  module snapshots into one configuration root. Any material change invalidates
  that root.
- **Independent review and CI:** require a clean source-bound hosted CI run,
  full Foundry qualification, exact artifact-root reproduction, and independent
  security review of the exact candidate.

The in-tree artifact gate checks package closure, deterministic export, pinned
compiler settings, Monad runtime/initcode limits, and the admin-facet runtime
and selector pins. Passing that gate only qualifies the artifact package; it
does not clear the economic or deployment blockers above.

Monad documentation currently lists a 128 KiB runtime limit and a 256 KiB
initcode limit for ordinary contract deployment. The profile enforces those
limits but does not claim Ethereum-size compatibility. See the [Monad developer
documentation](https://monad.docsbot.app/developer-essentials/differences).
