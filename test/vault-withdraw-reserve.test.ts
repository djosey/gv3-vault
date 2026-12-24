import { expect } from "chai";
import pkg from "hardhat";
import { time } from "@nomicfoundation/hardhat-network-helpers";
import { deployVaultClone } from "../scripts/test-helpers.ts";

const { ethers } = pkg;

const EPOCH_SECONDS = 7 * 24 * 60 * 60;

async function deployReserveFixture() {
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
    "Reserve Vault",
    "RSV",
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

describe("Vault withdrawReserve", () => {
  it("cannot pull LP principal after a short reward delivery", async () => {
    const { deployer, user, token, rewardsPool, vault, closeEpoch } = await deployReserveFixture();

    const depositAmount = ethers.parseEther("100");
    await token.mint(user.address, depositAmount);
    await token.connect(user).approve(await vault.getAddress(), depositAmount);
    await vault.connect(user).deposit(depositAmount, user.address);
    await closeEpoch();

    const vaultAddress = await vault.getAddress();
    await token.mint(vaultAddress, ethers.parseEther("10"));

    const rewardsPoolAddress = await rewardsPool.getAddress();
    await ethers.provider.send("hardhat_impersonateAccount", [rewardsPoolAddress]);
    await ethers.provider.send("hardhat_setBalance", [
      rewardsPoolAddress,
      ethers.toQuantity(ethers.parseEther("1")),
    ]);
    const poolSigner = await ethers.getSigner(rewardsPoolAddress);
    const vaultFromPool = await ethers.getContractAt("Vault", vaultAddress, poolSigner);
    await expect(vaultFromPool.onRewardsReceived(1, ethers.parseEther("50"))).to.be.revertedWithCustomError(
      vault,
      "Vault__RewardNotReceived",
    );
    await ethers.provider.send("hardhat_stopImpersonatingAccount", [rewardsPoolAddress]);

    expect(await vault.rewardsReserve()).to.equal(0n);
    await expect(
      vault.connect(deployer).withdrawReserve(deployer.address, ethers.parseEther("50")),
    ).to.be.revertedWithCustomError(vault, "Vault__InsufficientReserve");

    expect(await token.balanceOf(vaultAddress)).to.equal(depositAmount + ethers.parseEther("10"));
    expect(await vault.totalAssets()).to.equal(depositAmount + ethers.parseEther("10"));
    await expect(
      vault.connect(deployer).withdrawReserve(deployer.address, ethers.parseEther("10")),
    ).to.be.revertedWithCustomError(vault, "Vault__InsufficientReserve");
  });

  it("lets the owner withdraw only the booked rewards reserve after a received streaming reward", async () => {
    const { deployer, user, token, rewardsPool, vault, closeEpoch } = await deployReserveFixture();

    const depositAmount = ethers.parseEther("100");
    await token.mint(user.address, depositAmount);
    await token.connect(user).approve(await vault.getAddress(), depositAmount);
    await vault.connect(user).deposit(depositAmount, user.address);
    await closeEpoch();

    const vaultAddress = await vault.getAddress();
    const reward = ethers.parseEther("40");
    await token.mint(vaultAddress, reward);

    const rewardsPoolAddress = await rewardsPool.getAddress();
    await ethers.provider.send("hardhat_impersonateAccount", [rewardsPoolAddress]);
    await ethers.provider.send("hardhat_setBalance", [
      rewardsPoolAddress,
      ethers.toQuantity(ethers.parseEther("1")),
    ]);
    const poolSigner = await ethers.getSigner(rewardsPoolAddress);
    const vaultFromPool = await ethers.getContractAt("Vault", vaultAddress, poolSigner);
    await vaultFromPool.onRewardsReceived(1, reward);
    await ethers.provider.send("hardhat_stopImpersonatingAccount", [rewardsPoolAddress]);

    expect(await vault.rewardsReserve()).to.equal(reward);
    expect(await token.balanceOf(vaultAddress)).to.equal(depositAmount + reward);

    await vault.crystallizeStreamedRewards();
    const reserve = await vault.rewardsReserve();
    expect(reserve).to.be.gt(1n);
    expect(reserve).to.be.lte(reward);

    const withdrawAmount = reserve / 2n;
    const ownerBefore = await token.balanceOf(deployer.address);
    await vault.connect(deployer).withdrawReserve(deployer.address, withdrawAmount);

    expect(await token.balanceOf(deployer.address)).to.equal(ownerBefore + withdrawAmount);
    expect(await token.balanceOf(vaultAddress)).to.be.gte(depositAmount);
    expect(await vault.totalAssets()).to.be.gte(depositAmount);
    expect(await vault.rewardsReserve()).to.be.lt(reserve);
  });
});

