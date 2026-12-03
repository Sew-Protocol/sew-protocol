#!/usr/bin/env ts-node
import * as fs from 'fs';
import * as os from 'os';
import * as path from 'path';
import { Interface, keccak256, toUtf8Bytes } from 'ethers';
import { exportDeployables } from './_lib/deployables/export';
import { validateDeployables } from './_lib/deployables/validate';
import { loadAllowlist } from './_lib/deployables/allowlist';
import { sha256HexOfBuffer } from './_lib/hash';

const root = process.cwd();
const outDir = path.resolve(process.env.SEW_FORGE_OUT_DIR ?? path.join(root, 'out'));
const allowlist = loadAllowlist(path.join(root, 'config/deployable-allowlist.sew-dr-v3.json'));
const capabilities = JSON.parse(fs.readFileSync(
  path.join(root, 'config/sew-dr-v3-capabilities.json'), 'utf8'
)) as {
  profile: string;
  packageName: string;
  bundleVersion: string;
  targetNetwork: string;
  maxRuntimeBytes: number;
  maxInitcodeBytes: number;
  deploymentExecutable: boolean;
  qualificationStatus: string;
  capabilities: Record<string, boolean>;
  requiredArtifacts: string[];
  excludedArtifacts: string[];
  externalDependencies: Record<string, { address: string | null; runtimeCodeHash: string | null }> & {
    chainId: number | null;
  };
  requiredPostDeployAssertions: Array<{ target: string; getter: string; equals?: string | boolean; equalsZero?: boolean }>;
  blockedReasons: string[];
  runtimeQualification: {
    schema: string;
    configurationRootDomain: string;
    includeAllSelectableResolutionConfigs: boolean;
    includeContractRuntimeCodeHashes: boolean;
    includeAuthorityMatrix: boolean;
    includeEscrowModuleSnapshots: boolean;
    includeStakingAndSlashingParameters: boolean;
    includeExternalTokenIdentities: boolean;
    adminFacet: {
      storageLayoutId: string;
      expectedRuntimeCodeHash: string;
      permittedSelectorSetHash: string;
    };
    invalidateOn: string[];
  };
};
const scratch: string[] = [];

function assert(condition: unknown, message: string): asserts condition {
  if (!condition) throw new Error(message);
}

function tempdir(): string {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'sew-dr-v3-deployables-'));
  scratch.push(dir);
  return dir;
}

function main(): void {
  assert(allowlist.buildProfile === 'sew-dr-v3', 'allowlist profile is not sew-dr-v3');
  assert(allowlist.packageName === '@sew/deployables', 'unexpected package name');
  assert(allowlist.bundleVersion === '0.3.3', 'unexpected DR v3 bundle version');
  assert(allowlist.entries.length === 23, `expected 23 artifacts; got ${allowlist.entries.length}`);
  assert(capabilities.profile === allowlist.buildProfile, 'capability profile does not match allowlist');
  assert(capabilities.packageName === allowlist.packageName, 'capability package does not match allowlist');
  assert(capabilities.bundleVersion === allowlist.bundleVersion, 'capability version does not match allowlist');
  assert(capabilities.targetNetwork === 'Monad Testnet', 'DR v3 target must be Monad Testnet');
  assert(capabilities.maxRuntimeBytes === 131_072, 'Monad runtime limit must be 131,072 bytes');
  assert(capabilities.maxInitcodeBytes === 262_144, 'Monad initcode limit must be 262,144 bytes');
  assert(capabilities.deploymentExecutable === false, 'DR v3 remains blocked from deployment');
  assert(capabilities.qualificationStatus === 'blocked', 'DR v3 qualification must remain blocked');
  assert(capabilities.externalDependencies.chainId === 10_143, 'Monad Testnet chain ID pin is incorrect');
  assert(capabilities.blockedReasons.length >= 4, 'DR v3 blockers must be explicit');
  for (const dependency of ['existingTimelock', 'existingSewGovernanceToken', 'stableToken']) {
    assert(capabilities.externalDependencies[dependency].address === null,
      `${dependency} must remain unresolved until the target-chain identity is supplied`);
    assert(capabilities.externalDependencies[dependency].runtimeCodeHash === null,
      `${dependency} runtime identity must remain unresolved`);
  }

  const artifactNames = new Set(allowlist.entries.map((entry) => entry.contractName));
  for (const required of capabilities.requiredArtifacts) {
    assert(artifactNames.has(required), `required DR v3 artifact is absent: ${required}`);
  }
  for (const excluded of capabilities.excludedArtifacts) {
    assert(!artifactNames.has(excluded), `excluded capability artifact is allowlisted: ${excluded}`);
  }
  for (const enabled of ['internalResolverAppeals', 'bondLedgerCustody', 'drV3Staking', 'drV3Slashing', 'insurancePool']) {
    assert(capabilities.capabilities[enabled] === true, `${enabled} must be enabled in the DR v3 graph`);
  }
  for (const disabled of ['externalArbitration', 'yieldCustody', 'prfAdjudication']) {
    assert(capabilities.capabilities[disabled] === false, `${disabled} must remain excluded`);
  }

  const runtime = capabilities.runtimeQualification;
  assert(runtime.schema === 'sew-dr-v3-runtime-qualification.v1', 'unexpected runtime qualification schema');
  assert(runtime.configurationRootDomain === 'SEW_DR_V3_RUNTIME_CONFIGURATION_V1', 'unexpected configuration root domain');
  for (const [name, enabled] of Object.entries({
    includeAllSelectableResolutionConfigs: runtime.includeAllSelectableResolutionConfigs,
    includeContractRuntimeCodeHashes: runtime.includeContractRuntimeCodeHashes,
    includeAuthorityMatrix: runtime.includeAuthorityMatrix,
    includeEscrowModuleSnapshots: runtime.includeEscrowModuleSnapshots,
    includeStakingAndSlashingParameters: runtime.includeStakingAndSlashingParameters,
    includeExternalTokenIdentities: runtime.includeExternalTokenIdentities,
  })) assert(enabled, `runtime configuration root must include ${name}`);
  assert(runtime.adminFacet.storageLayoutId === 'SEW_DRM_ADMIN_FACET_STORAGE_V1', 'admin facet layout pin is missing');
  for (const event of [
    'ResolutionConfigPublished', 'ResolutionConfigActivated', 'ResolutionConfigSelectableSet',
    'AdminFacetUpdated', 'IncentiveModuleUpdated', 'StakingModuleUpdated',
    'SlashingModuleUpdated', 'ExternalResolverUpdated',
  ]) assert(runtime.invalidateOn.includes(event), `runtime qualification is not invalidated by ${event}`);

  const checks = new Set(capabilities.requiredPostDeployAssertions.map(
    (item) => `${item.target}.${item.getter}`
  ));
  for (const required of [
    'DecentralizedResolutionModule.stakingModule()',
    'DecentralizedResolutionModule.slashingModule()',
    'ResolverStakingModule.resolutionModule()',
    'ResolverStakingModule.slashingModule()',
    'ResolverStakingModule.stableOnlyCollateral()',
    'ResolverSlashingModule.stakingModule()',
    'ResolverSlashingModule.insurancePoolVault()',
    'ModuleSnapshotRegistry.getModule(escrow, YIELD_GEN)',
    'BondLedger.hasRole(AUTHORIZED_CALLER,ResolverIncentiveModuleV2BondLedger)',
  ]) assert(checks.has(required), `missing required post-deployment assertion: ${required}`);

  for (const entry of allowlist.entries) {
    const artifactPath = path.join(outDir, `${entry.contractName}.sol`, `${entry.contractName}.json`);
    if (!fs.existsSync(artifactPath)) throw new Error(`Missing Forge artifact for ${entry.contractName} in ${outDir}`);
  }

  const firstDir = tempdir();
  const secondDir = tempdir();
  const first = exportDeployables({ allowlist, outDir, exportDir: firstDir });
  const second = exportDeployables({ allowlist, outDir, exportDir: secondDir });
  validateDeployables({ allowlist, exportDir: firstDir });
  validateDeployables({ allowlist, exportDir: secondDir });

  assert(first.manifest.build.profile === 'sew-dr-v3', 'manifest profile is not sew-dr-v3');
  assert(first.manifest.source.repository === 'Sew-Protocol/sew-protocol', 'source repository is not canonical');
  assert(first.manifest.source.dirty === false, 'DR v3 bundle source is dirty or not commit-bound');
  assert(first.manifest.build.compiler.name === 'solc', 'unexpected compiler');
  assert(first.manifest.build.compiler.version.startsWith('0.8.37'), 'unexpected compiler version');
  assert(first.manifest.build.settings.evmVersion === 'osaka', 'unexpected EVM version');
  assert(first.manifest.build.settings.optimizerRuns === 200 && first.manifest.build.settings.viaIR,
    'unexpected optimizer/viaIR settings');
  assert(first.manifest.bundleRoot === second.manifest.bundleRoot, 'deterministic exports produced different roots');
  assert(Object.keys(first.manifest.artifacts).length === allowlist.entries.length, 'export differs from allowlist');

  for (const entry of allowlist.entries) {
    const record = first.manifest.artifacts[entry.artifactName];
    assert(record?.fullyQualifiedName === `${entry.sourcePath}:${entry.contractName}`,
      `manifest FQN mismatch for ${entry.artifactName}`);
    const firstBytes = fs.readFileSync(path.join(firstDir, 'artifacts', `${entry.artifactName}.json`));
    const secondBytes = fs.readFileSync(path.join(secondDir, 'artifacts', `${entry.artifactName}.json`));
    assert(sha256HexOfBuffer(firstBytes) === sha256HexOfBuffer(secondBytes),
      `independent artifact bytes differ for ${entry.artifactName}`);
    const artifact = JSON.parse(firstBytes.toString('utf8')) as {
      abi: unknown[];
      bytecode: string;
      deployedBytecode: string;
    };
    const runtimeBytes = (artifact.deployedBytecode.replace(/^0x/, '').length / 2);
    const initcodeBytes = (artifact.bytecode.replace(/^0x/, '').length / 2);
    assert(runtimeBytes <= capabilities.maxRuntimeBytes,
      `${entry.contractName} runtime is ${runtimeBytes} bytes; Monad limit is ${capabilities.maxRuntimeBytes}`);
    assert(initcodeBytes <= capabilities.maxInitcodeBytes,
      `${entry.contractName} initcode is ${initcodeBytes} bytes; Monad limit is ${capabilities.maxInitcodeBytes}`);
    if (entry.contractName === 'DRMAdminFacet') {
      const selectors: string[] = [];
      new Interface(artifact.abi as never[]).forEachFunction((fragment) => selectors.push(fragment.selector));
      selectors.sort();
      assert(keccak256(artifact.deployedBytecode) === runtime.adminFacet.expectedRuntimeCodeHash,
        'DRM admin facet runtime hash differs from profile pin');
      assert(keccak256(toUtf8Bytes(selectors.join(''))) === runtime.adminFacet.permittedSelectorSetHash,
        'DRM admin facet selector set differs from profile pin');
    }
  }

  console.log(
    `DR v3 artifact profile prepared but blocked; artifacts=${allowlist.entries.length}; ` +
    `bundleRoot=${first.manifest.bundleRoot}; source=${first.manifest.source.commit}`,
  );
}

try {
  main();
} finally {
  for (const dir of scratch) fs.rmSync(dir, { recursive: true, force: true });
}
