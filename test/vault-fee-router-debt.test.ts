import { expect } from "chai";
import pkg from "hardhat";
import { deployCustodyVaultFactoryWithBeacon } from "../scripts/lib/deployVaultBeacon.ts";
import { defaultVaultParams, wireFactoryFeeDefaults } from "../scripts/test-helpers.ts";

const { ethers } = pkg;

describe("Fee router debt", () => {
  it("does not send vault entry fees through the unused factory feeRouter", async () => {
    const [deployer, user] = await ethers.getSigners();

    const MockERC20 = await ethers.getContractFactory("MockERC20");
    const token = await MockERC20.deploy("GV3 Test Token", "GV3T");
    await token.waitForDeployment();

    const { vaultFactory } = await deployCustodyVaultFactoryWithBeacon(deployer.address);
    await wireFactoryFeeDefaults(vaultFactory, deployer.address);

    const FeeRouter = await ethers.getContractFactory("FeeRouter");
    const unusedRouter = await FeeRouter.deploy();
    await unusedRouter.waitForDeployment();
    await vaultFactory.setFeeRouter(await unusedRouter.getAddress());
    await vaultFactory.setEntryFeeLegs(100, 0, 0);

    await (await vaultFactory.createCustodyVault(
      await token.getAddress(),
      defaultVaultParams({ minDeposit: ethers.parseEther("1") }),
      "Fee Router Vault",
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

    expect(await vaultFactory.feeRouter()).to.equal(await unusedRouter.getAddress());
    expect(await token.balanceOf(await unusedRouter.getAddress())).to.equal(0n);
    expect(await token.balanceOf(vaultAddress)).to.be.lt(depositAmount);
  });

  it("lets any caller distribute tokens sitting on FeeRouter", async () => {
    const [deployer, stranger, treasury, manager] = await ethers.getSigners();

    const MockERC20 = await ethers.getContractFactory("MockERC20");
    const token = await MockERC20.deploy("GV3 Test Token", "GV3T");
    await token.waitForDeployment();

    const FeeRouter = await ethers.getContractFactory("FeeRouter");
    const router = await FeeRouter.deploy();
    await router.waitForDeployment();

    const burnAmt = ethers.parseEther("1");
    const daoAmt = ethers.parseEther("2");
    const managerAmt = ethers.parseEther("3");
    await token.mint(await router.getAddress(), burnAmt + daoAmt + managerAmt);

    const supplyBefore = await token.totalSupply();
    await router.connect(stranger).distribute(
      await token.getAddress(),
      treasury.address,
      manager.address,
      burnAmt,
      daoAmt,
      managerAmt,
    );

    expect(await token.totalSupply()).to.equal(supplyBefore - burnAmt);
    expect(await token.balanceOf(treasury.address)).to.equal(daoAmt);
    expect(await token.balanceOf(manager.address)).to.equal(managerAmt);
    expect(await token.balanceOf(await router.getAddress())).to.equal(0n);
    expect(deployer.address).to.not.equal(stranger.address);
  });
});
