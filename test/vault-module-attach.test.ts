import { expect } from "chai";
import pkg from "hardhat";
import { deployCustodyVaultFactoryWithBeacon } from "../scripts/lib/deployVaultBeacon.ts";
import { defaultVaultParams, wireFactoryFeeDefaults } from "../scripts/test-helpers.ts";

const { ethers } = pkg;

async function deployCustodyVault() {
  const [deployer, user] = await ethers.getSigners();

  const MockERC20 = await ethers.getContractFactory("MockERC20");
  const token = await MockERC20.deploy("GV3 Test Token", "GV3T");
  await token.waitForDeployment();

  const EpochController = await ethers.getContractFactory("EpochController");
  const epochController = await EpochController.deploy();
  await epochController.waitForDeployment();

  const RewardsPool = await ethers.getContractFactory("RewardsPool");
  const rewardsPool = await RewardsPool.deploy(await token.getAddress(), await epochController.getAddress());
  await rewardsPool.waitForDeployment();

  const { vaultFactory } = await deployCustodyVaultFactoryWithBeacon(deployer.address);
  await wireFactoryFeeDefaults(vaultFactory, deployer.address);

  const params = defaultVaultParams({ minDeposit: ethers.parseEther("1") });
  await (await vaultFactory.createCustodyVault(
    await token.getAddress(),
    params,
    "Attach Vault",
    "packages/npm-oracle",
    "",
  )).wait();

  const vaultAddress = await vaultFactory.vaults(0n);
  await vaultFactory.approveVault(vaultAddress);
  const vault = await ethers.getContractAt("Vault", vaultAddress);

  const depositAmount = ethers.parseEther("100");
  await token.mint(user.address, depositAmount);
  await token.connect(user).approve(vaultAddress, depositAmount);
  await vault.connect(user).deposit(depositAmount, user.address);

  return { deployer, user, token, epochController, rewardsPool, vaultFactory, vault, vaultAddress };
}

describe("Vault module attach", () => {
  it("fails closed on queue exits until GV3 modules are attached", async () => {
    const { deployer, vault } = await deployCustodyVault();

    await expect(vault.connect(deployer).queueExistingDeposit(ethers.parseEther("10"))).to.be.reverted;
    await expect(
      vault.connect(deployer).withdrawQueued(ethers.parseEther("10"), deployer.address),
    ).to.be.reverted;
  });

  it("lets a custody vault attach GV3 controller and pool later", async () => {
    const { deployer, epochController, rewardsPool, vault } = await deployCustodyVault();

    await vault.connect(deployer).attachGv3Modules(
      await epochController.getAddress(),
      await rewardsPool.getAddress(),
    );

    expect(await vault.epochController()).to.equal(await epochController.getAddress());
    expect(await vault.rewardsPool()).to.equal(await rewardsPool.getAddress());
  });

  it("does not let a newly installed epoch manager credit rewards without a transfer", async () => {
    const { deployer, epochController, rewardsPool, token, vault, vaultAddress } = await deployCustodyVault();
    const [, , attacker] = await ethers.getSigners();

    await vault.connect(deployer).attachGv3Modules(
      await epochController.getAddress(),
      await rewardsPool.getAddress(),
    );
    await vault.connect(deployer).setEpochManager(attacker.address);

    const reserveBefore = await vault.rewardsReserve();
    const assetsBefore = await vault.totalAssets();
    const balanceBefore = await token.balanceOf(vaultAddress);

    await expect(vault.connect(attacker).onRewardsReceived(1, ethers.parseEther("50"))).to.be.reverted;

    expect(await vault.rewardsReserve()).to.equal(reserveBefore);
    expect(await vault.totalAssets()).to.equal(assetsBefore);
    expect(await token.balanceOf(vaultAddress)).to.equal(balanceBefore);
  });

  it("treats onEpochClose as a no-op", async () => {
    const { deployer, token, vault, vaultAddress } = await deployCustodyVault();
    const assetsBefore = await vault.totalAssets();
    const balanceBefore = await token.balanceOf(vaultAddress);

    await expect(vault.connect(deployer).onEpochClose(1)).to.not.be.reverted;

    expect(await vault.totalAssets()).to.equal(assetsBefore);
    expect(await token.balanceOf(vaultAddress)).to.equal(balanceBefore);
  });

  it("does not let joinUniverse install a reward caller that credits without a transfer", async () => {
    const { deployer, epochController, token, vault, vaultAddress } = await deployCustodyVault();
    const [, , attacker] = await ethers.getSigners();

    const wiringId = await vault.universeWiringId("hostile");
    const UniverseStackWiring = await ethers.getContractFactory("UniverseStackWiring");
    const adapter = await UniverseStackWiring.deploy(wiringId);
    await adapter.waitForDeployment();

    await vault.connect(deployer).joinUniverse(
      wiringId,
      await epochController.getAddress(),
      attacker.address,
      "packages/npm-oracle",
      await adapter.getAddress(),
    );

    const reserveBefore = await vault.rewardsReserve();
    const assetsBefore = await vault.totalAssets();
    const balanceBefore = await token.balanceOf(vaultAddress);

    await expect(vault.connect(attacker).onRewardsReceived(1, ethers.parseEther("50"))).to.be.reverted;

    expect(await vault.rewardsReserve()).to.equal(reserveBefore);
    expect(await vault.totalAssets()).to.equal(assetsBefore);
    expect(await token.balanceOf(vaultAddress)).to.equal(balanceBefore);
  });
});

