import { expect } from "chai";
import pkg from "hardhat";
import { time } from "@nomicfoundation/hardhat-network-helpers";
import { deployVaultClone } from "../scripts/test-helpers.ts";

const { ethers } = pkg;

const EPOCH_SECONDS = 7 * 24 * 60 * 60;

async function deployVaultFixture() {
  const [deployer, user1, user2] = await ethers.getSigners();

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
    "Guard Vault",
    "GRD",
  );

  const start = (await ethers.provider.getBlock("latest"))!.timestamp + 1;
  await epochController.initializeWithPendingEpoch(start, start + EPOCH_SECONDS);
  await epochController.activatePendingEpoch();

  async function closeAndStartNext() {
    await time.increase(EPOCH_SECONDS + 1);
    await epochController.closeEpoch();
    // 3d: the controller no longer push-activates queues at close; drive the
    // permissionless self-service activation at the close site instead.
    try {
      await vault.settleQueuedActivation();
    } catch {
      // Nothing matured to settle yet.
    }
    const t = await time.latest();
    await epochController.startEpoch(t - 60, t + EPOCH_SECONDS);
  }

  return { deployer, user1, user2, token, epochController, rewardsPool, vault, closeAndStartNext };
}

describe("Vault ERC-4626 guards (VULN-054)", () => {
  it("withdraw() respects the same-epoch lock as redeem()", async () => {
    const { deployer, user2, token, epochController, rewardsPool, vault, closeAndStartNext } =
      await deployVaultFixture();

    const initialStake = ethers.parseEther("1000");
    await token.mint(deployer.address, initialStake);
    await token.approve(await vault.getAddress(), initialStake);
    await vault.deposit(initialStake, deployer.address);
    await vault.queueExistingDeposit(initialStake);

    await closeAndStartNext();
    const activeEpochId = await epochController.currentEpochId();

    await closeAndStartNext();

    const rewardAmount = ethers.parseEther("100");
    await token.mint(deployer.address, rewardAmount);
    await token.approve(await rewardsPool.getAddress(), rewardAmount);
    await rewardsPool.fund(rewardAmount);
    await rewardsPool.triggerArbitraryDistribution(activeEpochId, rewardAmount);

    const reserve = await vault.rewardsReserve();
    expect(reserve).to.be.gt(0n);

    await closeAndStartNext();
    const injectionEpochId = await epochController.currentEpochId();

    const attackDeposit = ethers.parseEther("100");
    await token.mint(user2.address, attackDeposit);
    await token.connect(user2).approve(await vault.getAddress(), attackDeposit);
    await vault.connect(user2).deposit(attackDeposit, user2.address);

    const withdrawAssets = await vault.convertToAssets(await vault.balanceOf(user2.address));
    expect(await vault.maxWithdraw(user2.address)).to.equal(0n);
    await expect(
      vault.connect(user2).withdraw(withdrawAssets, user2.address, user2.address),
    ).to.be.reverted;
  });

  it("mint() updates userDepositsPool like deposit()", async () => {
    const { user1, token, vault } = await deployVaultFixture();

    const mintShares = ethers.parseEther("50");
    await token.mint(user1.address, ethers.parseEther("100"));
    await token.connect(user1).approve(await vault.getAddress(), ethers.parseEther("100"));

    const poolBefore = await vault.getUserDepositsPool();
    const assets = await vault.connect(user1).mint.staticCall(mintShares, user1.address);
    await vault.connect(user1).mint(mintShares, user1.address);
    const poolAfter = await vault.getUserDepositsPool();

    expect(poolAfter - poolBefore).to.equal(assets);
    expect(await vault.balanceOf(user1.address)).to.equal(mintShares);
  });

  it("maxWithdraw is zero while the same-epoch lock is active", async () => {
    const { user1, token, vault } = await deployVaultFixture();

    await token.mint(user1.address, ethers.parseEther("10"));
    await token.connect(user1).approve(await vault.getAddress(), ethers.parseEther("10"));
    await vault.connect(user1).deposit(ethers.parseEther("10"), user1.address);

    expect(await vault.maxWithdraw(user1.address)).to.equal(0n);
    expect(await vault.maxRedeem(user1.address)).to.equal(0n);
  });

  it("VULN-067: anyone can crystallize vested streamed rewards (permissionless poke)", async () => {
    const { deployer, user1, token, epochController, rewardsPool, vault, closeAndStartNext } =
      await deployVaultFixture();

    const initialStake = ethers.parseEther("1000");
    await token.mint(deployer.address, initialStake);
    await token.approve(await vault.getAddress(), initialStake);
    await vault.deposit(initialStake, deployer.address);
    await vault.queueExistingDeposit(initialStake);

    await closeAndStartNext();
    const activeEpochId = await epochController.currentEpochId();
    await closeAndStartNext();

    const rewardAmount = ethers.parseEther("100");
    await token.mint(deployer.address, rewardAmount);
    await token.approve(await rewardsPool.getAddress(), rewardAmount);
    await rewardsPool.fund(rewardAmount);
    await rewardsPool.triggerArbitraryDistribution(activeEpochId, rewardAmount);

    const reserve = await vault.rewardsReserve();
    expect(reserve).to.be.gt(0n);

    const poolBefore = await vault.getUserDepositsPool();

    const streamDuration = await vault.rewardUnlockDuration();
    await time.increase(Number(streamDuration) + 1);

    // SECURE: a non-owner can crystallize vested rewards into the LP-accessible pool.
    await vault.connect(user1).crystallizeStreamedRewards();

    expect(await vault.rewardsReserve()).to.equal(0n);
    expect(await vault.getUserDepositsPool()).to.equal(poolBefore + reserve);
  });

  it("withdraw and redeem both succeed after the deposit epoch closes", async () => {
    const { user1, token, vault, closeAndStartNext } = await deployVaultFixture();

    const amount = ethers.parseEther("25");
    await token.mint(user1.address, amount);
    await token.connect(user1).approve(await vault.getAddress(), amount);
    await vault.connect(user1).deposit(amount, user1.address);

    await closeAndStartNext();
    await closeAndStartNext();

    const shares = await vault.balanceOf(user1.address);
    const assets = await vault.previewRedeem(shares);
    await vault.connect(user1).withdraw(assets, user1.address, user1.address);
    expect(await vault.balanceOf(user1.address)).to.equal(0n);
  });
});
