import { expect } from "chai";
import pkg from "hardhat";
import { time } from "@nomicfoundation/hardhat-network-helpers";
import { deployVaultClone } from "../scripts/test-helpers.ts";

const { ethers } = pkg;

const EPOCH_SECONDS = 7 * 24 * 60 * 60;

async function deployReceiptFixture() {
  const [deployer, user] = await ethers.getSigners();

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
    "Receipt Vault",
    "RCPT",
  );

  const start = (await ethers.provider.getBlock("latest"))!.timestamp + 1;
  await epochController.initializeWithPendingEpoch(start, start + EPOCH_SECONDS);
  await epochController.activatePendingEpoch();

  async function closeEpoch() {
    await time.increase(EPOCH_SECONDS + 1);
    await epochController.closeEpoch();
  }

  return { deployer, user, token, epochController, rewardsPool, vault, closeEpoch };
}

describe("Vault receipt-based rewards", () => {
  it("does not credit rewards or change NAV when onRewardsReceived arrives with no token transfer", async () => {
    const { user, token, rewardsPool, vault } = await deployReceiptFixture();

    const depositAmount = ethers.parseEther("100");
    await token.mint(user.address, depositAmount);
    await token.connect(user).approve(await vault.getAddress(), depositAmount);
    await vault.connect(user).deposit(depositAmount, user.address);

    const vaultAddress = await vault.getAddress();
    const balanceBefore = await token.balanceOf(vaultAddress);
    const reserveBefore = await vault.rewardsReserve();
    const totalAssetsBefore = await vault.totalAssets();

    const rewardsPoolAddress = await rewardsPool.getAddress();
    await ethers.provider.send("hardhat_impersonateAccount", [rewardsPoolAddress]);
    await ethers.provider.send("hardhat_setBalance", [
      rewardsPoolAddress,
      ethers.toQuantity(ethers.parseEther("1")),
    ]);
    const poolSigner = await ethers.getSigner(rewardsPoolAddress);
    const vaultFromPool = await ethers.getContractAt("Vault", vaultAddress, poolSigner);

    try {
      await vaultFromPool.onRewardsReceived(1, ethers.parseEther("50"));
    } catch {
      // Revert is acceptable if the vault refuses an unbacked reward credit.
    }
    await ethers.provider.send("hardhat_stopImpersonatingAccount", [rewardsPoolAddress]);

    expect(await token.balanceOf(vaultAddress)).to.equal(balanceBefore);
    expect(await vault.rewardsReserve()).to.equal(reserveBefore);
    expect(await vault.totalAssets()).to.equal(totalAssetsBefore);
  });

  it("credits received rewards immediately into NAV with no stream lock", async () => {
    const { user, token, rewardsPool, vault, closeEpoch } = await deployReceiptFixture();

    const depositAmount = ethers.parseEther("100");
    await token.mint(user.address, depositAmount);
    await token.connect(user).approve(await vault.getAddress(), depositAmount);
    await vault.connect(user).deposit(depositAmount, user.address);
    await closeEpoch();

    const assetsBefore = await vault.totalAssets();
    const reward = ethers.parseEther("40");
    const vaultAddress = await vault.getAddress();
    await token.mint(vaultAddress, reward);

    const rewardsPoolAddress = await rewardsPool.getAddress();
    await ethers.provider.send("hardhat_impersonateAccount", [rewardsPoolAddress]);
    await ethers.provider.send("hardhat_setBalance", [
      rewardsPoolAddress,
      ethers.toQuantity(ethers.parseEther("1")),
    ]);
    const poolSigner = await ethers.getSigner(rewardsPoolAddress);
    const vaultFromPool = await ethers.getContractAt("Vault", vaultAddress, poolSigner);
    await vaultFromPool.onRewardsReceivedImmediate(1, reward);
    await ethers.provider.send("hardhat_stopImpersonatingAccount", [rewardsPoolAddress]);

    expect(await vault.streamLocked()).to.equal(0n);
    expect(await vault.rewardsReserve()).to.equal(0n);
    expect(await vault.totalAssets()).to.equal(assetsBefore + reward);

    const shares = await vault.balanceOf(user.address);
    expect(await vault.maxRedeem(user.address)).to.equal(shares);
  });

  it("rejects a short reward transfer and leaves NAV and reserve unchanged", async () => {
    const { user, token, rewardsPool, vault, closeEpoch } = await deployReceiptFixture();

    const depositAmount = ethers.parseEther("100");
    await token.mint(user.address, depositAmount);
    await token.connect(user).approve(await vault.getAddress(), depositAmount);
    await vault.connect(user).deposit(depositAmount, user.address);
    await closeEpoch();

    const vaultAddress = await vault.getAddress();
    const claimed = ethers.parseEther("50");
    const delivered = ethers.parseEther("10");
    await token.mint(vaultAddress, delivered);

    const balanceBefore = await token.balanceOf(vaultAddress);
    const reserveBefore = await vault.rewardsReserve();
    const totalAssetsBefore = await vault.totalAssets();

    const rewardsPoolAddress = await rewardsPool.getAddress();
    await ethers.provider.send("hardhat_impersonateAccount", [rewardsPoolAddress]);
    await ethers.provider.send("hardhat_setBalance", [
      rewardsPoolAddress,
      ethers.toQuantity(ethers.parseEther("1")),
    ]);
    const poolSigner = await ethers.getSigner(rewardsPoolAddress);
    const vaultFromPool = await ethers.getContractAt("Vault", vaultAddress, poolSigner);

    await expect(vaultFromPool.onRewardsReceived(1, claimed)).to.be.revertedWithCustomError(
      vault,
      "Vault__RewardNotReceived",
    );
    await ethers.provider.send("hardhat_stopImpersonatingAccount", [rewardsPoolAddress]);

    expect(await token.balanceOf(vaultAddress)).to.equal(balanceBefore);
    expect(await vault.rewardsReserve()).to.equal(reserveBefore);
    expect(await vault.totalAssets()).to.equal(totalAssetsBefore);
  });
});

