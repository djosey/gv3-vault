import { expect } from "chai";
import pkg from "hardhat";
import { time } from "@nomicfoundation/hardhat-network-helpers";
import { deployCustodyVaultFactoryWithBeacon } from "../scripts/lib/deployVaultBeacon.ts";
import { defaultVaultParams, deployVaultClone, wireFactoryFeeDefaults } from "../scripts/test-helpers.ts";

const { ethers } = pkg;

const EPOCH_SECONDS = 7 * 24 * 60 * 60;

describe("Vault withdrawal liveness", () => {
  it("lets a custody vault redeem while no epoch controller is attached", async () => {
    const [deployer, user] = await ethers.getSigners();

    const MockERC20 = await ethers.getContractFactory("MockERC20");
    const token = await MockERC20.deploy("GV3 Test Token", "GV3T");
    await token.waitForDeployment();

    const { vaultFactory } = await deployCustodyVaultFactoryWithBeacon(deployer.address);
    await wireFactoryFeeDefaults(vaultFactory, deployer.address);

    await (await vaultFactory.createCustodyVault(
      await token.getAddress(),
      defaultVaultParams({ minDeposit: ethers.parseEther("1") }),
      "Liveness Vault",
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

    const shares = await vault.balanceOf(user.address);
    await expect(vault.connect(user).redeem(shares, user.address, user.address)).to.not.be.reverted;
    expect(await token.balanceOf(user.address)).to.equal(depositAmount);
  });

  it("keeps redeem locked when an attached controller is paused and the epoch never closes", async () => {
    const [deployer, user] = await ethers.getSigners();

    const MockERC20 = await ethers.getContractFactory("MockERC20");
    const token = await MockERC20.deploy("GV3 Test Token", "GV3T");

    const EpochController = await ethers.getContractFactory("EpochController");
    const epochController = await EpochController.deploy();

    const RewardsPool = await ethers.getContractFactory("RewardsPool");
    const rewardsPool = await RewardsPool.deploy(await token.getAddress(), await epochController.getAddress());

    const vault = await deployVaultClone(
      deployer,
      await token.getAddress(),
      await epochController.getAddress(),
      await rewardsPool.getAddress(),
      {
        minDeposit: ethers.parseEther("1"),
        entryManagerBps: 0,
        exitVaultBps: 0,
        injectionManagerBps: 0,
        managementManagerBps: 0,
      },
      "Paused Clock Vault",
      "PCV",
    );

    const start = (await ethers.provider.getBlock("latest"))!.timestamp + 1;
    await epochController.initializeWithPendingEpoch(start, start + EPOCH_SECONDS);
    await epochController.activatePendingEpoch();

    const depositAmount = ethers.parseEther("100");
    await token.mint(user.address, depositAmount);
    await token.connect(user).approve(await vault.getAddress(), depositAmount);
    await vault.connect(user).deposit(depositAmount, user.address);

    await epochController.pauseTransitions();
    await time.increase(EPOCH_SECONDS + 1);
    await expect(epochController.closeEpoch()).to.be.reverted;

    const shares = await vault.balanceOf(user.address);
    expect(await vault.maxRedeem(user.address)).to.equal(0n);
    await expect(vault.connect(user).redeem(shares, user.address, user.address)).to.be.reverted;
    expect(await token.balanceOf(await vault.getAddress())).to.equal(depositAmount);
  });
});
