import { expect } from "chai";
import pkg from "hardhat";
import { time } from "@nomicfoundation/hardhat-network-helpers";
import { deployVaultClone } from "../scripts/test-helpers.ts";

const { ethers } = pkg;

const EPOCH_SECONDS = 7 * 24 * 60 * 60;

async function deployVaultFixture() {
  const [deployer, user1] = await ethers.getSigners();

  const MockERC20 = await ethers.getContractFactory("MockERC20");
  const token = await MockERC20.deploy("GV3 Test Token", "GV3T");

  const EpochController = await ethers.getContractFactory("EpochController");
  const epochController = await EpochController.deploy();

  const RewardsPool = await ethers.getContractFactory("RewardsPool");
  const rewardsPool = await RewardsPool.deploy(await token.getAddress(), await epochController.getAddress());

  const vaultParams = {
    minDeposit: ethers.parseEther("1"),
    entryManagerBps: 0,
        exitVaultBps: 0,
        injectionManagerBps: 0,
        managementManagerBps: 0,
  };
  const vault = await deployVaultClone(
    deployer,
    await token.getAddress(),
    await epochController.getAddress(),
    await rewardsPool.getAddress(),
    vaultParams,
    "No Pause Withdraw Vault",
    "NPW",
  );

  const start = (await ethers.provider.getBlock("latest"))!.timestamp + 1;
  await epochController.initializeWithPendingEpoch(start, start + EPOCH_SECONDS);
  await epochController.activatePendingEpoch();

  async function closeAndStartNext() {
    await time.increase(EPOCH_SECONDS + 1);
    await epochController.closeEpoch();
    try {
      await vault.settleQueuedActivation();
    } catch {
      /* nothing to settle */
    }
    const t = await time.latest();
    await epochController.startEpoch(t - 60, t + EPOCH_SECONDS);
  }

  return { deployer, user1, token, epochController, vault, closeAndStartNext };
}

describe("Vault owner cannot pause withdrawals", () => {
  it("has no pauseWithdrawals entrypoint and redeem works outside same-epoch lock", async () => {
    const { deployer, user1, token, vault, closeAndStartNext } = await deployVaultFixture();

    expect((vault as { pauseWithdrawals?: unknown }).pauseWithdrawals).to.equal(undefined);

    const depositAmount = ethers.parseEther("100");
    await token.mint(user1.address, depositAmount);
    await token.connect(user1).approve(await vault.getAddress(), depositAmount);
    await vault.connect(user1).deposit(depositAmount, user1.address);

    await closeAndStartNext();

    const shares = await vault.balanceOf(user1.address);
    expect(shares).to.be.gt(0n);
    expect(await vault.maxRedeem(user1.address)).to.equal(shares);

    await expect(vault.connect(user1).redeem(shares / 2n, user1.address, user1.address)).to.not.be.reverted;

    await expect(vault.connect(deployer).pauseDeposits()).to.not.be.reverted;
    expect(await vault.depositsPaused()).to.equal(true);
  });
});
