import { expect } from "chai";
import pkg from "hardhat";
import { deployVaultFactoryWithBeacon } from "../scripts/lib/deployVaultBeacon.ts";
import { deployVaultLogicLibrary } from "../scripts/lib/deployVaultLibraries.ts";
import { defaultVaultParams, wireFactoryFeeDefaults } from "../scripts/test-helpers.ts";

const { ethers } = pkg;

describe("Vault beacon upgrade", () => {
  it("upgrades implementation in-place; vault address and shares unchanged", async () => {
    const [deployer, creator] = await ethers.getSigners();

    const MockERC20 = await ethers.getContractFactory("MockERC20");
    const token = await MockERC20.deploy("GV3 Test Token", "GV3T");
    await token.waitForDeployment();

    const EpochController = await ethers.getContractFactory("EpochController");
    const epochController = await EpochController.deploy();
    await epochController.waitForDeployment();

    const RewardsPool = await ethers.getContractFactory("RewardsPool");
    const rewardsPool = await RewardsPool.deploy(await token.getAddress(), await epochController.getAddress());
    await rewardsPool.waitForDeployment();
    await epochController.setRewardsPool(await rewardsPool.getAddress());

    const { vaultFactory, vaultBeacon } = await deployVaultFactoryWithBeacon(
      await epochController.getAddress(),
      await rewardsPool.getAddress(),
      deployer.address,
    );
    await wireFactoryFeeDefaults(vaultFactory, deployer.address);
    await epochController.setAuthorizedFactory(await vaultFactory.getAddress());

    const params = defaultVaultParams({ minDeposit: ethers.parseEther("1") });
    const tx = await vaultFactory.connect(creator).createVault(
      await token.getAddress(),
      params,
      "Beacon Test Vault",
      "packages/npm-oracle",
      "",
    );
    await tx.wait();
    const vaultAddress = await vaultFactory.vaults(0n);

    const vaultBefore = await ethers.getContractAt("Vault", vaultAddress);
    const defaultSleeveId = ethers.keccak256(ethers.toUtf8Bytes("universe:default"));
    const sleeveModuleBefore = await vaultBefore.sleeveModule();
    expect(await vaultBefore.defaultWiringId()).to.equal(defaultSleeveId);
    expect(sleeveModuleBefore).to.not.equal(ethers.ZeroAddress);

    const { vaultLogicAddress, vaultSleeveLogicAddress } = await deployVaultLogicLibrary();
    const VaultV2 = await ethers.getContractFactory("VaultV2", {
      libraries: { VaultLogic: vaultLogicAddress, VaultSleeveLogic: vaultSleeveLogicAddress },
    });
    const vaultV2Impl = await VaultV2.deploy();
    await vaultV2Impl.waitForDeployment();
    await vaultBeacon.connect(deployer).upgradeTo(await vaultV2Impl.getAddress());

    const vaultAfter = await ethers.getContractAt("VaultV2", vaultAddress);
    await vaultAfter.connect(creator).setBeaconVersion(2n);
    expect(await vaultAfter.beaconVersion()).to.equal(2n);
    expect(await vaultAfter.defaultWiringId()).to.equal(defaultSleeveId);
    expect(await vaultAfter.sleeveModule()).to.equal(sleeveModuleBefore);
  });
});
