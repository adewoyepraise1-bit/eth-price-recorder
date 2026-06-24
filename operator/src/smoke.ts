import { formatEther, parseEther, type Address } from 'viem';
import {
  publicClient,
  getWalletClient,
  requireContractAddress,
  recorderAbi,
  ritualWalletAbi,
  findHttpExecutor,
  RITUAL_WALLET,
  formatE8,
} from './chain.js';

const DEPOSIT_RITUAL = process.env.DEPOSIT_RITUAL || '1';
const LOCK_DURATION = BigInt(process.env.LOCK_DURATION || '100000');

/**
 * End-to-end proof: trigger one immediate recording via the deployed contract,
 * wait for the async HTTP call to settle, and read the stored price back on-chain.
 */
async function main() {
  const contract = requireContractAddress();
  const { walletClient, account } = getWalletClient();

  // Ensure the contract is configured.
  const executor = (await publicClient.readContract({
    address: contract,
    abi: recorderAbi,
    functionName: 'httpExecutor',
  })) as Address;
  if (executor === '0x0000000000000000000000000000000000000000') {
    console.log('Contract not configured yet — configuring with a live executor...');
    const { teeAddress } = await findHttpExecutor();
    const url = process.env.API_URL || 'https://api.coinbase.com/v2/prices/ETH-USD/spot';
    const key = process.env.PRICE_JSON_KEY || 'amount';
    const h = await walletClient.writeContract({
      address: contract,
      abi: recorderAbi,
      functionName: 'configure',
      args: [teeAddress, url, key],
    });
    await publicClient.waitForTransactionReceipt({ hash: h });
    console.log(`  Configured with executor ${teeAddress}`);
  }

  // triggerNow is an EOA-originated async call → fees charged to the EOA's RitualWallet.
  const eoaBal = (await publicClient.readContract({
    address: RITUAL_WALLET,
    abi: ritualWalletAbi,
    functionName: 'balanceOf',
    args: [account.address],
  })) as bigint;
  if (eoaBal < parseEther('0.05')) {
    console.log(`Funding EOA RitualWallet (${formatEther(eoaBal)} RITUAL is low)...`);
    const h = await walletClient.writeContract({
      address: RITUAL_WALLET,
      abi: ritualWalletAbi,
      functionName: 'deposit',
      args: [LOCK_DURATION],
      value: parseEther(DEPOSIT_RITUAL),
    });
    await publicClient.waitForTransactionReceipt({ hash: h });
  }

  const before = (await publicClient.readContract({
    address: contract,
    abi: recorderAbi,
    functionName: 'historyLength',
  })) as bigint;

  console.log('Triggering an immediate price recording (async HTTP call)...');
  const hash = await walletClient.writeContract({
    address: contract,
    abi: recorderAbi,
    functionName: 'triggerNow',
    args: [],
    gas: 5_000_000n,
  });
  console.log(`  tx: ${hash}`);
  const receipt = await publicClient.waitForTransactionReceipt({ hash });
  console.log(`  settled in block ${receipt.blockNumber} (status: ${receipt.status})`);

  // Poll for the new record (a couple of blocks of slack).
  for (let i = 0; i < 30; i++) {
    const len = (await publicClient.readContract({
      address: contract,
      abi: recorderAbi,
      functionName: 'historyLength',
    })) as bigint;
    if (len > before) {
      const rec = (await publicClient.readContract({
        address: contract,
        abi: recorderAbi,
        functionName: 'latest',
      })) as {
        priceE8: bigint;
        timestamp: bigint;
        blockNumber: bigint;
        executionIndex: bigint;
        success: boolean;
        rawAmount: string;
      };
      console.log('\n✓ Price recorded on-chain:');
      console.log(`    success     : ${rec.success}`);
      console.log(`    ETH/USD     : ${rec.success ? `$${formatE8(rec.priceE8)}` : '(failed)'}`);
      console.log(`    rawAmount   : ${rec.rawAmount}`);
      console.log(`    priceE8     : ${rec.priceE8}`);
      console.log(`    block       : ${rec.blockNumber}`);
      console.log(`    timestamp   : ${new Date(Number(rec.timestamp) * 1000).toISOString()}`);
      process.exit(rec.success ? 0 : 2);
    }
    await new Promise((r) => setTimeout(r, 1000));
  }

  console.error('\nNo new record appeared within timeout. Check executor availability and fees.');
  process.exit(1);
}

main().catch((e) => {
  console.error('\nsmoke failed:', e.shortMessage || e.message || e);
  process.exit(1);
});
