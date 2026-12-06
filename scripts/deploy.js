// Deploy + smoke test for AgentPurse on Base Sepolia (ethers v6).
// Expects DEPLOYER_KEY in the environment (testnet key only, never committed).
const {ethers} = require('ethers');

const RPC = 'https://base-sepolia-rpc.publicnode.com';
const artifact = require('../src/AgentPurse.json'); // {abi, bytecode} from solc

(async () => {
  const L2 = new ethers.JsonRpcProvider(RPC);
  const owner = new ethers.Wallet(process.env.DEPLOYER_KEY, L2);
  const agent = ethers.Wallet.createRandom(); // demo agent key, testnet only
  const factory = new ethers.ContractFactory(artifact.abi, artifact.bytecode, owner);
  const c = await factory.deploy(owner.address, agent.address);
  await c.waitForDeployment();
  console.log('AgentPurse deployed at', await c.getAddress());
  // see README for the full smoke-test sequence (executeIntent / approvePending / rejectPending)
})().catch(e => {console.error(e); process.exit(1)});
