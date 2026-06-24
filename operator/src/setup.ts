import { formatEther, parseEther, type Address } from 'viem';
import {
  publicClient,
  getWalletClient,
  requireContractAddress,
  recorderAbi,
  ritualWalletAbi,
  findHttpExecutor,
  RITUAL_WALLET,
} from './chain.js';

// --- Tunables (env-overridable) -------------------------------------------
const API_URL = process.env.API_URL || 'https://api.coinbase.com/v2/prices/ETH-USD/spot';
const PRICE_JSON_KEY = process.env.PRICE_JSON_KEY || 'amount';
const HTTP_TTL = BigInt(process.env.HTTP_TTL || '100');

const START_DELAY = Number(process.env.START_DELAY || '5'); // blocks until first run
const FREQUENCY = Number(process.env.FREQUENCY || '300'); // blocks between runs (~1.75 min)
const NUM_CALLS = Number(process.env.NUM_CALLS || '24'); // number of recordings
const GAS_LIMIT = Number(process.env.GAS_LIMIT || '3000000');
const SCHEDULER_TTL = Number(process.env.SCHEDULER_TTL || '200'); // drift + settlement window

const DEPOSIT_RITUAL = process.env.DEPOSIT_RITUAL || '1'; // per wallet (contract + EOA)
const LOCK_DURATION = BigInt(process.env.LOCK_DURATION || '100000');

async function ensureDeposit(owner: Address, beneficiary: 'eoa' | 'contract', contract: Address) {
  const { walletClient, account } = getWalletClient();
  const target = beneficiary === 'eoa' ? account.address : contract;

  const bal = (await publicClient.readContract({
    address: RITUAL_WALLET,
    abi: ritualWalletAbi,
    functionName: 'balanceOf',
    args: [target],
  })) as bigint;

  const want = parseEther(DEPOSIT_RITUAL);
  if (bal >= want) {
    console.log(`  ${beneficiary} RitualWallet balance ok: ${formatEther(bal)} RITUAL`);
    return;
  }

  if (beneficiary === 'eoa') {
    const hash = await walletClient.writeContract({
      address: RITUAL_WALLET,
      abi: ritualWalletAbi,
      functionName: 'deposit',
      args: [LOCK_DURATION],
      value: want,
    });
    await publicClient.waitForTransactionReceipt({ hash });
    console.log(`  EOA RitualWallet funded with ${DEPOSIT_RITUAL} RITUAL (tx ${hash})`);
  } else {
    // depositForFees credits the contract (msg.sender at RitualWallet is the contract).
    const hash = await walletClient.writeContract({
      address: contract,
      abi: recorderAbi,
      functionName: 'depositForFees',
      args: [LOCK_DURATION],
      value: want,
    });
    await publicClient.waitForTransactionReceipt({ hash });
    console.log(`  Contract RitualWallet funded with ${DEPOSIT_RITUAL} RITUAL (tx ${hash})`);
  }
}

async function main() {
  const contract = requireContractAddress();
  const { walletClient, account } = getWalletClient();

  console.log(`Operator: ${account.address}`);
  console.log(`Contract: ${contract}\n`);

  // Sanity: caller must be the owner.
  const owner = (await publicClient.readContract({
    address: contract,
    abi: recorderAbi,
    functionName: 'owner',
  })) as Address;
  if (owner.toLowerCase() !== account.address.toLowerCase()) {
    throw new Error(`PRIVATE_KEY (${account.address}) is not the contract owner (${owner}).`);
  }

  const nativeBal = await publicClient.getBalance({ address: account.address });
  console.log(`Native RITUAL balance: ${formatEther(nativeBal)}`);
  if (nativeBal < parseEther(DEPOSIT_RITUAL) * 2n) {
    console.warn(
      '  ⚠ Low native balance. Get testnet RITUAL: https://faucet.ritualfoundation.org ' +
        `(address ${account.address})`,
    );
  }

  // 1. Pick a live HTTP executor and configure the contract.
  console.log('\n[1/4] Finding HTTP executor...');
  const { teeAddress } = await findHttpExecutor();
  console.log(`  Using executor ${teeAddress}`);

  console.log('[2/4] Configuring contract (executor, url, json key)...');
  {
    const hash = await walletClient.writeContract({
      address: contract,
      abi: recorderAbi,
      functionName: 'configure',
      args: [teeAddress, API_URL, PRICE_JSON_KEY],
    });
    await publicClient.waitForTransactionReceipt({ hash });
    // keep httpTtl in sync if it differs from default
    const ttlHash = await walletClient.writeContract({
      address: contract,
      abi: recorderAbi,
      functionName: 'setHttpTtl',
      args: [HTTP_TTL],
    });
    await publicClient.waitForTransactionReceipt({ hash: ttlHash });
    console.log(`  Configured. url=${API_URL} key=${PRICE_JSON_KEY} httpTtl=${HTTP_TTL}`);
  }

  // 2. Fund fees: contract (for scheduler) and EOA (for triggerNow smoke tests).
  console.log('[3/4] Funding RitualWallet balances...');
  await ensureDeposit(owner, 'contract', contract);
  await ensureDeposit(owner, 'eoa', contract);

  // 3. Start the recurring schedule.
  console.log('[4/4] Starting recurring schedule...');
  if (FREQUENCY * NUM_CALLS > 10_000) {
    throw new Error(
      `FREQUENCY(${FREQUENCY}) * NUM_CALLS(${NUM_CALLS}) = ${FREQUENCY * NUM_CALLS} exceeds ` +
        'MAX_LIFESPAN (10000). Lower one of them.',
    );
  }
  const gp = await publicClient.getGasPrice();
  const maxFeePerGas = gp * 2n > 2_000_000_000n ? gp * 2n : 2_000_000_000n;

  const hash = await walletClient.writeContract({
    address: contract,
    abi: recorderAbi,
    functionName: 'startSchedule',
    args: [START_DELAY, NUM_CALLS, FREQUENCY, GAS_LIMIT, maxFeePerGas, SCHEDULER_TTL],
  });
  const receipt = await publicClient.waitForTransactionReceipt({ hash });

  const callId = (await publicClient.readContract({
    address: contract,
    abi: recorderAbi,
    functionName: 'activeScheduleId',
  })) as bigint;

  console.log(`\n✓ Schedule started (callId=${callId}) in tx ${hash} [block ${receipt.blockNumber}]`);
  console.log(
    `  Records every ${FREQUENCY} blocks, ${NUM_CALLS} times, first run in ~${START_DELAY} blocks.`,
  );
  console.log('  Watch it work:  npm run watch');
  console.log('  Force one now:  npm run smoke');
}

main().catch((e) => {
  console.error('\nsetup failed:', e.shortMessage || e.message || e);
  process.exit(1);
});
