import { expect } from "chai";
import pkg from "hardhat";
import { time } from "@nomicfoundation/hardhat-network-helpers";
import { deployVaultClone } from "../scripts/test-helpers.ts";

const { ethers } = pkg;

const SEVEN_DAYS = 7 * 24 * 60 * 60;
const ONE_ETHER = ethers.parseEther("1");

async function deployStreamingVaultFixture() {
  const [deployer, alice, attacker, rewardsPoolSigner] = await ethers.getSigners();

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
    "Stream Vault",
    "STRM",
  );

  const start = (await ethers.provider.getBlock("latest"))!.timestamp + 1;
  await epochController.initializeWithPendingEpoch(start, start + SEVEN_DAYS);
  await epochController.activatePendingEpoch();

  const rewardsPoolAddress = await rewardsPool.getAddress();

  async function deliverRewards(amount: bigint, epochId = 1n) {
    const vaultAddress = await vault.getAddress();
    await token.mint(vaultAddress, amount);
    await ethers.provider.send("hardhat_impersonateAccount", [rewardsPoolAddress]);
    await ethers.provider.send("hardhat_setBalance", [
      rewardsPoolAddress,
      ethers.toQuantity(ethers.parseEther("1")),
    ]);
    const poolSigner = await ethers.getSigner(rewardsPoolAddress);
    const vaultFromPool = await ethers.getContractAt("Vault", vaultAddress, poolSigner);
    await vaultFromPool.onRewardsReceived(epochId, amount);
    await ethers.provider.send("hardhat_stopImpersonatingAccount", [rewardsPoolAddress]);
  }

  async function pps() {
    const supply = await vault.totalSupply();
    if (supply === 0n) return 0n;
    return (await vault.totalAssets()) * ONE_ETHER / supply;
  }

  return {
    deployer,
    alice,
    attacker,
    token,
    epochController,
    rewardsPool,
    vault,
    deliverRewards,
    pps,
  };
}

describe("Vault reward streaming", () => {
  it("does not jump PPS on reward receipt and unlocks linearly over time", async () => {
    const fx = await deployStreamingVaultFixture();
    const deposit = ethers.parseEther("1000");

    await fx.token.mint(fx.alice.address, deposit);
    await fx.token.connect(fx.alice).approve(await fx.vault.getAddress(), deposit);
    await fx.vault.connect(fx.alice).deposit(deposit, fx.alice.address);

    const ppsBefore = await fx.pps();
    const assetsBefore = await fx.vault.totalAssets();

    const reward = ethers.parseEther("100");
    await fx.deliverRewards(reward);

    expect(await fx.vault.rewardsReserve()).to.equal(reward);
    expect(await fx.vault.streamLocked()).to.equal(reward);
    expect(await fx.vault.totalAssets()).to.equal(assetsBefore);
    expect(await fx.pps()).to.equal(ppsBefore);

    const quarter = BigInt(SEVEN_DAYS / 4);
    await time.increase(quarter);
    await fx.vault.crystallizeStreamedRewards();
    expect(await fx.vault.totalAssets()).to.be.closeTo(assetsBefore + reward / 4n, ethers.parseEther("0.001"));

    await time.increase(quarter);
    await fx.vault.crystallizeStreamedRewards();
    expect(await fx.vault.totalAssets()).to.be.closeTo(assetsBefore + reward / 2n, ethers.parseEther("0.001"));

    await time.increase(quarter);
    await fx.vault.crystallizeStreamedRewards();
    expect(await fx.vault.totalAssets()).to.be.closeTo(assetsBefore + (reward * 3n) / 4n, ethers.parseEther("0.001"));

    await time.increase(quarter + 1n);
    await fx.vault.crystallizeStreamedRewards();
    expect(await fx.vault.totalAssets()).to.equal(assetsBefore + reward);
    expect(await fx.vault.streamLocked()).to.equal(0n);
    expect(await fx.pps()).to.be.gt(ppsBefore);
  });

  it("denies JIT reward sniping: attacker cannot capture locked rewards on immediate exit", async () => {
    const fx = await deployStreamingVaultFixture();
    const amount = ethers.parseEther("1000");

    await fx.token.mint(fx.alice.address, amount);
    await fx.token.connect(fx.alice).approve(await fx.vault.getAddress(), amount);
    await fx.vault.connect(fx.alice).deposit(amount, fx.alice.address);

    await fx.token.mint(fx.attacker.address, amount);
    await fx.token.connect(fx.attacker).approve(await fx.vault.getAddress(), amount);

    // Attacker deposits in epoch 1; advance so same-epoch lock clears before reward.
    await fx.vault.connect(fx.attacker).deposit(amount, fx.attacker.address);
    await time.increase(SEVEN_DAYS + 1);
    await fx.epochController.closeEpoch();
    const nextStart = Number(await time.latest()) - 60;
    await fx.epochController.startEpoch(nextStart, nextStart + SEVEN_DAYS);

    const attackerSharesBefore = await fx.vault.balanceOf(fx.attacker.address);
    const attackerAssetsBefore = await fx.vault.convertToAssets(attackerSharesBefore);

    await fx.deliverRewards(ethers.parseEther("1000"), 2n);

    const attackerShares = await fx.vault.balanceOf(fx.attacker.address);
    await fx.vault.connect(fx.attacker).redeem(attackerShares, fx.attacker.address, fx.attacker.address);

    const attackerBalance = await fx.token.balanceOf(fx.attacker.address);
    const rewardCaptured = attackerBalance > amount ? attackerBalance - amount : 0n;
    expect(rewardCaptured).to.be.lt(ethers.parseEther("1"));
    expect(attackerBalance).to.be.closeTo(attackerAssetsBefore, ethers.parseEther("1"));
  });

  it("uses weighted-average duration for overlapping reward receipts", async () => {
    const fx = await deployStreamingVaultFixture();
    const deposit = ethers.parseEther("1000");
    await fx.token.mint(fx.alice.address, deposit);
    await fx.token.connect(fx.alice).approve(await fx.vault.getAddress(), deposit);
    await fx.vault.connect(fx.alice).deposit(deposit, fx.alice.address);

    const rewardA = ethers.parseEther("100");
    await fx.deliverRewards(rewardA, 1n);
    const endAfterA = await fx.vault.streamEnd();

    await time.increase(SEVEN_DAYS / 2);
    await fx.vault.crystallizeStreamedRewards();
    const ppsMid = await fx.pps();

    const rewardB = ethers.parseEther("20");
    await fx.deliverRewards(rewardB, 2n);
    const endAfterB = await fx.vault.streamEnd();
    const now = BigInt(await time.latest());
    const remaining = endAfterB - now;

    // Weighted average: (100 * 3.5d + 20 * 7d) / 120 ≈ 4.08d remaining, not a fresh 7d for all 120.
    expect(remaining).to.be.lt(BigInt(SEVEN_DAYS));
    expect(remaining).to.be.gt(BigInt(SEVEN_DAYS / 2));
    expect(endAfterB).to.not.equal(endAfterA + BigInt(SEVEN_DAYS));

    const ppsAfterB = await fx.pps();
    expect(ppsAfterB).to.be.closeTo(ppsMid, ethers.parseEther("0.0001"));
  });

  it("lets mid-stream depositors benefit only from future unlock", async () => {
    const fx = await deployStreamingVaultFixture();
    const aliceDeposit = ethers.parseEther("1000");
    await fx.token.mint(fx.alice.address, aliceDeposit);
    await fx.token.connect(fx.alice).approve(await fx.vault.getAddress(), aliceDeposit);
    await fx.vault.connect(fx.alice).deposit(aliceDeposit, fx.alice.address);

    await fx.deliverRewards(ethers.parseEther("100"), 1n);
    await time.increase(SEVEN_DAYS / 2);
    await fx.vault.crystallizeStreamedRewards();

    const ppsBeforeBob = await fx.pps();
    const bobDeposit = ethers.parseEther("500");
    await fx.token.mint(fx.attacker.address, bobDeposit);
    await fx.token.connect(fx.attacker).approve(await fx.vault.getAddress(), bobDeposit);
    await fx.vault.connect(fx.attacker).deposit(bobDeposit, fx.attacker.address);

    const bobShares = await fx.vault.balanceOf(fx.attacker.address);
    const bobEntryAssets = await fx.vault.convertToAssets(bobShares);
    expect(bobEntryAssets).to.be.closeTo(bobDeposit, ethers.parseEther("0.01"));
    expect(await fx.pps()).to.be.closeTo(ppsBeforeBob, ethers.parseEther("0.0001"));

    await time.increase(SEVEN_DAYS / 2 + 1);
    await fx.vault.crystallizeStreamedRewards();
    const bobExit = await fx.vault.convertToAssets(bobShares);
    expect(bobExit).to.be.gt(bobDeposit);
    expect(bobExit - bobDeposit).to.be.lt(ethers.parseEther("60"));
  });

  it("blocks full exit while stream is locked and prevents stranded rewards", async () => {
    const fx = await deployStreamingVaultFixture();
    const deposit = ethers.parseEther("1000");
    await fx.token.mint(fx.alice.address, deposit);
    await fx.token.connect(fx.alice).approve(await fx.vault.getAddress(), deposit);
    await fx.vault.connect(fx.alice).deposit(deposit, fx.alice.address);

    await fx.vault.connect(fx.deployer).setRewardUnlockDuration(30 * 24 * 60 * 60);
    await fx.deliverRewards(ethers.parseEther("100"), 1n);

    // Clear same-epoch redeem lock (epoch boundary only — stream still mostly locked).
    await time.increase(SEVEN_DAYS + 1);
    await fx.epochController.closeEpoch();
    const nextStart = Number(await time.latest()) - 60;
    await fx.epochController.startEpoch(nextStart, nextStart + SEVEN_DAYS);

    const shares = await fx.vault.balanceOf(fx.alice.address);
    await expect(
      fx.vault.connect(fx.alice).redeem(shares, fx.alice.address, fx.alice.address),
    ).to.be.reverted;
    expect(await fx.vault.totalSupply()).to.be.gt(0n);
    expect(await fx.vault.streamLocked()).to.be.gt(0n);
    expect(await fx.vault.rewardsReserve()).to.be.gt(0n);
  });

  it("reverts deprecated lump injection paths", async () => {
    const fx = await deployStreamingVaultFixture();
    await expect(fx.vault.connect(fx.deployer).injectRewards(1n, 1n)).to.be.reverted;
    await expect(fx.vault.injectRewardsAfterWindow()).to.be.reverted;
  });

  it("maintains stream invariants under random sequences", async () => {
    const fx = await deployStreamingVaultFixture();
    await fx.token.mint(fx.alice.address, ethers.parseEther("10000"));
    await fx.token.connect(fx.alice).approve(await fx.vault.getAddress(), ethers.parseEther("10000"));

    for (let i = 0; i < 8; i++) {
      const depositAmt = ethers.parseEther(String(100 + i * 50));
      await fx.vault.connect(fx.alice).deposit(depositAmt, fx.alice.address);

      const ppsBefore = await fx.pps();
      const reward = ethers.parseEther(String(10 + i * 5));
      await fx.deliverRewards(reward, BigInt(i + 1));

      expect(await fx.pps()).to.be.closeTo(ppsBefore, ethers.parseEther("0.0001"));
      expect(await fx.vault.streamLocked()).to.be.lte(await fx.vault.rewardsReserve());

      await time.increase(Number(BigInt(SEVEN_DAYS) / 3n));
      await fx.vault.crystallizeStreamedRewards();

      const balance = await fx.token.balanceOf(await fx.vault.getAddress());
      expect(await fx.vault.rewardsReserve()).to.be.lte(balance);
      expect(await fx.vault.streamLocked()).to.be.lte(await fx.vault.rewardsReserve());
    }
  });
});
