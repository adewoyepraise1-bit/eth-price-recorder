import { formatEther, type Address } from 'viem';
import {
  publicClient,
  requireContractAddress,
  recorderAbi,
  formatE8,
} from './chain.js';

type Record = {
  priceE8: bigint;
  timestamp: bigint;
  blockNumber: bigint;
  executionIndex: bigint;
  success: boolean;
  rawAmount: string;
};

async function snapshot(contract: Address) {
  const [owner, executor, url, activeId, len, feeBal] = await Promise.all([
    publicClient.readContract({ address: contract, abi: recorderAbi, functionName: 'owner' }),
    publicClient.readContract({ address: contract, abi: recorderAbi, functionName: 'httpExecutor' }),
    publicClient.readContract({ address: contract, abi: recorderAbi, functionName: 'apiUrl' }),
    publicClient.readContract({ address: contract, abi: recorderAbi, functionName: 'activeScheduleId' }),
    publicClient.readContract({ address: contract, abi: recorderAbi, functionName: 'historyLength' }),
    publicClient.readContract({ address: contract, abi: recorderAbi, functionName: 'feeBalance' }),
  ]);

  const block = await publicClient.getBlockNumber();
  const contractWalletBal = feeBal as bigint;

  console.clear();
  console.log(`ETHPriceRecorder @ ${contract}`);
  console.log(`block ${block}  |  ${new Date().toLocaleTimeString()}`);
  console.log('─'.repeat(64));
  console.log(`owner            ${owner}`);
  console.log(`executor         ${executor}`);
  console.log(`apiUrl           ${url}`);
  console.log(`activeScheduleId ${activeId}`);
  console.log(`fee balance      ${formatEther(contractWalletBal)} RITUAL (contract)`);
  console.log(`records stored   ${len}`);

  const n = len as bigint;
  if (n > 0n) {
    const start = n > 8n ? n - 8n : 0n;
    const recs = (await publicClient.readContract({
      address: contract,
      abi: recorderAbi,
      functionName: 'getRecords',
      args: [start, n - start],
    })) as Record[];

    console.log('─'.repeat(64));
    console.log('recent records (latest last):');
    for (const r of recs) {
      const idx = r.executionIndex === 2n ** 64n - 1n ? 'manual' : `#${r.executionIndex}`;
      const when = new Date(Number(r.timestamp) * 1000).toLocaleString();
      const price = r.success ? `$${formatE8(r.priceE8)}` : `FAILED(${r.rawAmount})`;
      console.log(`  blk ${r.blockNumber}  ${idx.padEnd(7)}  ${price.padEnd(14)}  ${when}`);
    }
  } else {
    console.log('\n(no records yet — wait for the first scheduled run, or `npm run smoke`)');
  }
}

async function main() {
  const contract = requireContractAddress();
  const watch = process.argv.includes('--watch');

  await snapshot(contract);
  if (!watch) return;

  // Refresh every ~6s.
  // eslint-disable-next-line no-constant-condition
  while (true) {
    await new Promise((r) => setTimeout(r, 6000));
    await snapshot(contract).catch((e) => console.error('refresh error:', e.message));
  }
}

main().catch((e) => {
  console.error(e.shortMessage || e.message || e);
  process.exit(1);
});
