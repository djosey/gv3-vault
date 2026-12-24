import { expect } from "chai";
import pkg from "hardhat";
import { time } from "@nomicfoundation/hardhat-network-helpers";
import { deployVaultClone } from "../scripts/test-helpers.ts";

const { ethers } = pkg;

const SEVEN_DAYS = 7 * 24 * 60 * 60;

async function deployLiquidityFixture() {
  const [deployer, alice, bob, rewardsPoolSigner] = await ethers.getSigners();

  const MockERC20 = await ethers.getContractFactory("MockERC20");
  const token = await MockERC20.deploy("GV3 Test Token", "GV3T");

  const EpochController = await ethers.getContractFactory("EpochController");
  const epochController = await EpochController.deploy();

  const RewardsPool = await ethers.getContractFactory("RewardsPool");
  const rewardsPool = await RewardsPool.deploy(await token.getAddress(), await epochController.getAddress());

  const vaultParams = {
    minDeposit: 0,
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
    "Liquidity Vault",
    "LIQ",
  );

  const start = (await ethers.provider.getBlock("latest"))!.timestamp + 1;
  await epochController.initializeWithPendingEpoch(start, start + SEVEN_DAYS);
  await epochController.activatePendingEpoch();
  // registerVault is handled by factory.approveVault inside deployVaultClone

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

  async function clearSameEpochRedeemLock() {
    await time.increase(SEVEN_DAYS + 1);
    await epochController.closeEpoch();
    const nextStart = Number(await time.latest()) - 60;
    await epochController.startEpoch(nextStart, nextStart + SEVEN_DAYS);
  }

  return { deployer, alice, bob, token, epochController, vault, deliverRewards, clearSameEpochRedeemLock };
}

describe("Vault minimum liquidity (ML-01)", () => {
  it("blocks full redeem while streamLocked > 0", async () => {
    const fx = await deployLiquidityFixture();
    const deposit = ethers.parseEther("1000");

    await fx.token.mint(fx.alice.address, deposit);
    await fx.token.connect(fx.alice).approve(await fx.vault.getAddress(), deposit);
    await fx.vault.connect(fx.alice).deposit(deposit, fx.alice.address);

    await fx.deliverRewards(ethers.parseEther("100"), 1n);
    expect(await fx.vault.streamLocked()).to.be.gt(0n);
    expect(await fx.vault.rewardsReserve()).to.be.gt(0n);

    await fx.clearSameEpochRedeemLock();

    const shares = await fx.vault.balanceOf(fx.alice.address);
    await expect(
      fx.vault.connect(fx.alice).redeem(shares, fx.alice.address, fx.alice.address),
    ).to.be.reverted;
    expect(await fx.vault.totalSupply()).to.equal(shares);
  });

  it("allows partial redeem while rewards are still locked", async () => {
    const fx = await deployLiquidityFixture();
    const deposit = ethers.parseEther("1000");

    for (const user of [fx.alice, fx.bob]) {
      await fx.token.mint(user.address, deposit);
      await fx.token.connect(user).approve(await fx.vault.getAddress(), deposit);
      await fx.vault.connect(user).deposit(deposit, user.address);
    }

    await fx.deliverRewards(ethers.parseEther("100"), 1n);
    await fx.clearSameEpochRedeemLock();

    const aliceShares = await fx.vault.balanceOf(fx.alice.address);
    const partial = aliceShares / 2n;
    await fx.vault.connect(fx.alice).redeem(partial, fx.alice.address, fx.alice.address);
    expect(await fx.vault.totalSupply()).to.be.gt(0n);
    expect(await fx.vault.balanceOf(fx.alice.address)).to.equal(aliceShares - partial);
  });

  it("allows full redeem after stream fully crystallizes", async () => {
    const fx = await deployLiquidityFixture();
    const deposit = ethers.parseEther("1000");

    await fx.token.mint(fx.alice.address, deposit);
    await fx.token.connect(fx.alice).approve(await fx.vault.getAddress(), deposit);
    await fx.vault.connect(fx.alice).deposit(deposit, fx.alice.address);

    await fx.deliverRewards(ethers.parseEther("100"), 1n);
    await fx.clearSameEpochRedeemLock();

    await time.increase(SEVEN_DAYS + 1);
    await fx.vault.crystallizeStreamedRewards();

    expect(await fx.vault.streamLocked()).to.equal(0n);
    expect(await fx.vault.rewardsReserve()).to.equal(0n);

    const shares = await fx.vault.balanceOf(fx.alice.address);
    await fx.vault.connect(fx.alice).redeem(shares, fx.alice.address, fx.alice.address);
    expect(await fx.vault.totalSupply()).to.equal(0n);
  });
});
