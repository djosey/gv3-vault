import pkg from "hardhat";
import { deployVaultFactoryWithBeacon } from "./lib/deployVaultBeacon.ts";

const { ethers } = pkg;

const ERC20_BALANCE_ABI = ["function balanceOf(address account) view returns (uint256)"];

function attachErc20(address: string) {
  return new ethers.Contract(address, ERC20_BALANCE_ABI, ethers.provider);
}

export function defaultVaultParams(overrides: {
  minDeposit: bigint;
  entryManagerBps?: number;
  exitVaultBps?: number;
  injectionManagerBps?: number;
  managementManagerBps?: number;
}) {
  return {
    minDeposit: overrides.minDeposit,
    entryManagerBps: overrides.entryManagerBps ?? 0,
    exitVaultBps: overrides.exitVaultBps ?? 0,
    injectionManagerBps: overrides.injectionManagerBps ?? 0,
    managementManagerBps: overrides.managementManagerBps ?? 0,
  };
}

export async function ensureFactoryFeeCaps(factory: any) {
  const maxInj = await factory.maxInjectionManagerBps();
  if (maxInj !== 0n && maxInj !== 0) return;
  await factory.setEntryFeeLegs(0, 0, 10000);
  await factory.setExitFeeLegs(0, 0, 10000);
  await factory.setInjectionFeeLegs(0, 0, 10000);
  await factory.setManagementFeeLegs(0, 0, 10000);
}

async function createVaultViaFactory(
  factory: any,
  token: any,
  signer: any,
  params: ReturnType<typeof defaultVaultParams>,
  creatorLabel: string,
  projectRoot = "packages/npm-oracle",
  lockfileRelativePath = "",
): Promise<string> {
  await ensureFactoryFeeCaps(factory);
  const factoryAddr = await factory.getAddress();
  const tokenAddr = token.target ?? (await token.getAddress());
  const creationFee: bigint = await factory.creationFeeWei();
  if (creationFee > 0n) {
    await token.connect(signer).approve(factoryAddr, creationFee);
  }
  const tx = await factory.connect(signer).createVault(
    tokenAddr,
    params,
    creatorLabel,
    projectRoot,
    lockfileRelativePath,
  );
  await tx.wait();
  const count = await factory.getVaultCount();
  return (await factory.vaults(count - 1n)) as string;
}

export async function wireFactoryFeeDefaults(factory: any, treasury: string) {
  const FeeRouter = await ethers.getContractFactory("FeeRouter");
  const feeRouter = await FeeRouter.deploy();
  await feeRouter.waitForDeployment();
  await factory.setTreasury(treasury);
  await factory.setFeeRouter(await feeRouter.getAddress());
  await factory.setEntryFeeLegs(0, 0, 10000);
  await factory.setExitFeeLegs(0, 0, 10000);
  await factory.setInjectionFeeLegs(0, 0, 10000);
  await factory.setManagementFeeLegs(0, 0, 10000);
}

export async function deployVaultClone(
  signer: any,
  asset: string,
  epochControllerAddr: string,
  rewardsPoolAddr: string,
  params: any,
  name: string,
  _symbol?: string,
  _vaultIdOneBased?: bigint,
): Promise<any> {
  void _symbol;
  void _vaultIdOneBased;
  const { vaultFactory: factory } = await deployVaultFactoryWithBeacon(
    epochControllerAddr,
    rewardsPoolAddr,
  );
  await wireFactoryFeeDefaults(factory, await signer.getAddress());
  const epochController = await ethers.getContractAt("EpochController", epochControllerAddr);
  await epochController.setAuthorizedFactory(await factory.getAddress());
  const vaultAddr = await createVaultViaFactory(
    factory,
    { target: asset, getAddress: async () => asset },
    signer,
    params,
    name,
  );
  await factory.connect(signer).approveVault(vaultAddr);
  return ethers.getContractAt("Vault", vaultAddr, signer);
}

async function getVestedPending(vault: any): Promise<bigint> {
  if (typeof vault.getVestedPending !== "function") return 0n;
  try {
    return await vault.getVestedPending();
  } catch {
    return 0n;
  }
}

export async function getVaultBuckets(vault: any) {
  let userDepositsPool = 0n;
  let activatedStakePool = 0n;
  let totalQueuedAssets = 0n;
  let rewardsReserve = 0n;
  let totalAssets = 0n;

  try {
    if (typeof vault.getUserDepositsPool === "function") userDepositsPool = await vault.getUserDepositsPool();
  } catch {
    userDepositsPool = 0n;
  }
  try {
    if (typeof vault.getActivatedStakePool === "function") activatedStakePool = await vault.getActivatedStakePool();
  } catch {
    activatedStakePool = 0n;
  }
  try {
    if (typeof vault.totalQueuedAssets === "function") totalQueuedAssets = await vault.totalQueuedAssets();
  } catch {
    totalQueuedAssets = 0n;
  }
  try {
    if (typeof vault.rewardsReserve === "function") rewardsReserve = await vault.rewardsReserve();
  } catch {
    rewardsReserve = 0n;
  }
  try {
    if (typeof vault.totalAssets === "function") totalAssets = await vault.totalAssets();
  } catch {
    totalAssets = 0n;
  }

  return { userDepositsPool, activatedStakePool, totalQueuedAssets, rewardsReserve, totalAssets };
}

export async function assertAccountingInvariant(
  vault: any,
  context: string = "",
  tolerance: bigint = 0n,
): Promise<void> {
  const buckets = await getVaultBuckets(vault);
  const totalAssets = buckets.totalAssets;
  const rewardsReserve = buckets.rewardsReserve;
  const assetAddress = await vault.asset();
  const token = attachErc20(assetAddress);
  const actualBalance = await token.balanceOf(vault.target);
  const vestedPending = await getVestedPending(vault);
  const ledgerTotal = totalAssets + rewardsReserve;
  const surplus = ledgerTotal > actualBalance ? ledgerTotal - actualBalance : 0n;
  const deficit = actualBalance > ledgerTotal ? actualBalance - ledgerTotal : 0n;

  if (surplus > tolerance) {
    if (vestedPending > 0n && surplus <= vestedPending + tolerance) return;
  } else if (deficit <= tolerance) {
    return;
  }

  const difference = surplus > 0n ? surplus : deficit;
  if (difference > tolerance) {
    throw new Error(`Accounting invariant violation${context ? ` (${context})` : ""}`);
  }
}