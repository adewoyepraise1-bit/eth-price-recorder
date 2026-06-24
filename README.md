# ETH Price Recorder — an autonomous on-chain agent on Ritual Chain

A smart contract that **wakes itself up on a fixed block interval** (via the Ritual
Scheduler) and, on each wake-up, **fetches the live ETH/USD price over HTTP** (via the
Ritual HTTP precompile) and **stores it on-chain**. There is no off-chain bot, cron job,
or oracle — the fetch, parse, and storage all happen inside the contract during a
TEE-verified async execution.

The off-chain scripts in `operator/` only **deploy, configure, fund, and read** the
contract. They never fetch the price themselves.

```
 ┌──────────────┐  every N blocks   ┌────────────────────┐  GET price   ┌──────────────┐
 │  Scheduler   │ ────────────────▶ │  ETHPriceRecorder  │ ───────────▶ │  HTTP        │
 │  0x56e7…8B   │  recordPrice()    │  (your contract)   │   0x0801     │  precompile  │
 └──────────────┘                   └─────────┬──────────┘              └──────┬───────┘
                                              │  parse + store                 │ TEE
                                    on-chain  ▼  PriceRecord[]      response ◀──┘ executor
```

## How it works

1. The Scheduler calls `recordPrice(executionIndex)` every `FREQUENCY` blocks.
2. `recordPrice` calls the **HTTP precompile (`0x0801`)** — a short-running async (SPC)
   call. The scheduled tx is deferred; a TEE executor performs the GET request; the tx is
   re-executed with the response injected inline, so state writes persist.
3. The contract decodes the HTTP response, extracts the price with an in-contract JSON
   number parser, and appends a `PriceRecord { priceE8, timestamp, blockNumber,
   executionIndex, success, rawAmount }` to on-chain `history`.
4. Prices are stored scaled by `1e8` (e.g. `$3456.78` → `345678000000`).

**Key Ritual mechanics handled correctly:**
- One async precompile call per scheduled execution.
- Scheduler `payer = address(this)`; the contract's RitualWallet balance funds executions.
- `scheduler_ttl` (200) sized to cover trigger drift **and** async settlement.
- `FREQUENCY * NUM_CALLS <= 10000` (MAX_LIFESPAN) enforced.
- Callbacks restricted to the Scheduler; config/admin restricted to the owner.

## Prerequisites

- [Foundry](https://book.getfoundry.sh/) (`forge`)
- Node.js 20+
- Testnet RITUAL for the owner wallet `0x0889C3Bf5c0a52B5b0eB0BDFd99EdFF90c37dFE1`
  — claim at <https://faucet.ritualfoundation.org>

## Setup

Copy `.env.example` to `.env` and set `PRIVATE_KEY` (the key for `0x0889…dFE1`). Leave
`CONTRACT_ADDRESS` blank for now.

**1. Build + test contracts**

```bash
cd contracts
forge install foundry-rs/forge-std --no-git   # first time only
forge build
forge test -vv                                 # 18 tests
```

**2. Deploy to Ritual Chain.** The deploy script reads `PRIVATE_KEY` from the environment.
Foundry only auto-loads a `.env` from the directory you run `forge` in, so pass the values
explicitly:

```powershell
# Windows PowerShell (run from contracts/)
$env:PRIVATE_KEY = "0xYOUR_PRIVATE_KEY"
forge script script/Deploy.s.sol:DeployScript --rpc-url https://rpc.ritualfoundation.org --broadcast -vvvv
```

```bash
# bash (run from contracts/)
PRIVATE_KEY=0xYOUR_PRIVATE_KEY \
forge script script/Deploy.s.sol:DeployScript --rpc-url https://rpc.ritualfoundation.org --broadcast -vvvv
```

Copy the `ETHPriceRecorder deployed to: 0x...` line into `.env` as `CONTRACT_ADDRESS`.

```bash
# 3. Configure executor + price URL, fund fees, and start the schedule
cd ../operator
npm install
npm run setup
```

## Run & observe

```bash
npm run find-executor   # list live HTTP executors
npm run smoke           # force one recording right now and read it back on-chain
npm run watch           # live dashboard of stored prices (refreshes every 6s)
npm run status          # one-shot snapshot
npm run cancel          # stop the recurring schedule
```

`npm run smoke` is the fastest end-to-end proof: it triggers an immediate fetch, waits for
the async settlement, then reads the stored price from chain state.

## Configuration (`.env`)

| Var | Default | Meaning |
|-----|---------|---------|
| `API_URL` | Coinbase ETH-USD spot | JSON price endpoint (GET) |
| `PRICE_JSON_KEY` | `amount` | JSON key holding the decimal price |
| `FREQUENCY` | `300` | Blocks between recordings (~1.75 min at ~350ms) |
| `NUM_CALLS` | `24` | Number of recordings (`FREQUENCY*NUM_CALLS ≤ 10000`) |
| `START_DELAY` | `5` | Blocks until the first recording |
| `SCHEDULER_TTL` | `200` | Drift + settlement window per execution (max 500) |
| `HTTP_TTL` | `100` | Blocks the executor has to fulfil the HTTP call |
| `DEPOSIT_RITUAL` | `1` | RITUAL deposited per wallet (contract + EOA) |

### Changing the price source

The default uses Coinbase (`{"data":{"amount":"3456.78",...}}`, key `amount`). To use a
different API, set `API_URL` and `PRICE_JSON_KEY`, re-run `npm run setup` (or call
`configure` directly). The in-contract parser reads the first `"<key>": <number|"number">`
it finds and accepts up to 8 decimal places.

> Note: TEE executors call from datacenter IPs. Some APIs (e.g. CoinGecko free tier) may
> rate-limit datacenter ranges; Coinbase's public endpoint is generally reachable.

## Project layout

```
eth-price-recorder/
├── contracts/
│   ├── src/ETHPriceRecorder.sol     # the autonomous agent
│   ├── test/ETHPriceRecorder.t.sol  # 18 unit tests (parsing, recording, access control)
│   └── script/Deploy.s.sol
└── operator/
    └── src/
        ├── chain.ts          # chain config, clients, ABIs, executor lookup
        ├── findExecutor.ts   # list HTTP executors
        ├── setup.ts          # configure + fund + start schedule
        ├── smoke.ts          # trigger one recording, read it back
        ├── status.ts         # dashboard (--watch)
        └── cancel.ts         # stop the schedule
```

## Contract interface (highlights)

| Function | Access | Purpose |
|----------|--------|---------|
| `configure(executor, url, jsonKey)` | owner | set price source + executor |
| `depositForFees(lockDuration)` payable | anyone | fund the contract's RitualWallet |
| `startSchedule(startDelay, numCalls, frequency, gasLimit, maxFeePerGas, schedulerTtl)` | owner | begin recurring recordings |
| `recordPrice(executionIndex)` | scheduler | the scheduled callback (fetch + store) |
| `triggerNow()` | owner | record once immediately |
| `cancelSchedule()` | owner | stop |
| `latest()` / `latestPriceE8()` / `getRecords(start,count)` / `historyLength()` | view | read prices |

All async/testnet tokens are free; deploy and spend liberally.
