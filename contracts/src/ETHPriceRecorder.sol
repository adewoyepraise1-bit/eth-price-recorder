// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @notice Minimal RitualWallet interface — fee deposits for async precompile calls.
interface IRitualWallet {
    function deposit(uint256 lockDuration) external payable;
    function balanceOf(address user) external view returns (uint256);
}

/// @notice Ritual Scheduler system contract interface (full overload).
interface IScheduler {
    function schedule(
        bytes calldata data,
        uint32 gas,
        uint32 startBlock,
        uint32 numCalls,
        uint32 frequency,
        uint32 ttl,
        uint256 maxFeePerGas,
        uint256 maxPriorityFeePerGas,
        uint256 value,
        address payer
    ) external returns (uint256 callId);

    function cancel(uint256 callId) external;
}

/**
 * @title ETHPriceRecorder
 * @notice An autonomous on-chain agent for Ritual Chain. The Scheduler wakes the
 *         contract on a fixed block interval; on each wake-up the contract calls the
 *         HTTP precompile (0x0801) to fetch the live ETH/USD price from a public API,
 *         parses the decimal amount in-contract, and appends an immutable record to
 *         on-chain storage.
 *
 *         Everything runs on-chain: there is no off-chain bot, cron, or oracle. The
 *         off-chain operator scripts only deploy, configure, fund, and read this
 *         contract — they never fetch the price themselves.
 *
 * @dev    Execution model: the scheduled callback `recordPrice` triggers a short-running
 *         async (SPC) HTTP call. The builder defers the scheduled tx, an executor performs
 *         the HTTP request in a TEE, and the tx is re-executed with the response injected
 *         inline. State writes in `recordPrice` therefore persist normally. See the Ritual
 *         async lifecycle (overview skill) for details.
 */
contract ETHPriceRecorder {
    // ----------------------------------------------------------------------------------
    // Constants
    // ----------------------------------------------------------------------------------

    /// @notice HTTP call precompile (short-running async).
    address internal constant HTTP_PRECOMPILE = 0x0000000000000000000000000000000000000801;
    /// @notice RitualWallet — holds locked fees that pay executors for async calls.
    address internal constant RITUAL_WALLET = 0x532F0dF0896F353d8C3DD8cc134e8129DA2a3948;

    /// @notice Fixed-point scale for stored prices (1e8, i.e. 8 decimals, Chainlink-style).
    uint256 public constant PRICE_DECIMALS = 8;
    uint256 internal constant PRICE_SCALE = 1e8;

    /// @notice Sentinel execution index used for manual (owner-triggered) records.
    uint64 internal constant MANUAL_INDEX = type(uint64).max;

    // ----------------------------------------------------------------------------------
    // Storage
    // ----------------------------------------------------------------------------------

    /// @notice One immutable observation of the ETH/USD price.
    struct PriceRecord {
        uint256 priceE8; // price scaled by 1e8 (0 if the fetch/parse failed)
        uint64 timestamp; // block.timestamp at record time
        uint64 blockNumber; // block.number at record time
        uint64 executionIndex; // scheduler execution index (MANUAL_INDEX for manual triggers)
        bool success; // true when HTTP 200 + parse succeeded
        string rawAmount; // raw extracted amount string, or a short error reason
    }

    IScheduler public immutable scheduler;
    address public owner;

    /// @notice TEE executor address (node.teeAddress) used for HTTP calls. Owner-set.
    address public httpExecutor;
    /// @notice The price API endpoint to GET. Must return JSON. Owner-set.
    string public apiUrl;
    /// @notice JSON key whose value holds the decimal price (e.g. "amount"). Owner-set.
    string public priceJsonKey;
    /// @notice Async TTL (in blocks) granted to the executor to fulfil the HTTP call.
    uint256 public httpTtl;

    /// @notice The Scheduler callId of the active recurring schedule (0 when none).
    uint256 public activeScheduleId;

    /// @notice Append-only history of recorded prices.
    PriceRecord[] public history;

    // ----------------------------------------------------------------------------------
    // Events
    // ----------------------------------------------------------------------------------

    event Configured(address indexed executor, string url, string jsonKey, uint256 httpTtl);
    event FeesDeposited(address indexed from, uint256 amount, uint256 lockDuration);
    event ScheduleStarted(uint256 indexed callId, uint32 startBlock, uint32 numCalls, uint32 frequency);
    event ScheduleCancelled(uint256 indexed callId);
    event PriceRecorded(uint64 indexed executionIndex, uint256 priceE8, string rawAmount, uint64 timestamp);
    event RecordFailed(uint64 indexed executionIndex, uint16 status, string reason);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    // ----------------------------------------------------------------------------------
    // Errors
    // ----------------------------------------------------------------------------------

    error NotOwner();
    error NotScheduler();
    error ExecutorNotSet();
    error UrlNotSet();
    error NoActiveSchedule();
    error PrecompileCallFailed();
    error ZeroAddress();

    // ----------------------------------------------------------------------------------
    // Modifiers
    // ----------------------------------------------------------------------------------

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyScheduler() {
        if (msg.sender != address(scheduler)) revert NotScheduler();
        _;
    }

    // ----------------------------------------------------------------------------------
    // Construction & configuration
    // ----------------------------------------------------------------------------------

    /// @param _scheduler The Ritual Scheduler system contract address.
    constructor(address _scheduler) {
        if (_scheduler == address(0)) revert ZeroAddress();
        owner = msg.sender;
        scheduler = IScheduler(_scheduler);
        priceJsonKey = "amount";
        httpTtl = 100;
        emit OwnershipTransferred(address(0), msg.sender);
    }

    /// @notice Set the executor, price API URL, and JSON key for price extraction.
    /// @param executor TEE executor address (from TEEServiceRegistry node.teeAddress).
    /// @param url      JSON price endpoint (https:// GET).
    /// @param jsonKey  JSON key whose string/number value is the decimal price.
    function configure(address executor, string calldata url, string calldata jsonKey) external onlyOwner {
        if (executor == address(0)) revert ExecutorNotSet();
        if (bytes(url).length == 0) revert UrlNotSet();
        httpExecutor = executor;
        apiUrl = url;
        priceJsonKey = jsonKey;
        emit Configured(executor, url, jsonKey, httpTtl);
    }

    /// @notice Update the async TTL (blocks) granted to the executor.
    function setHttpTtl(uint256 ttl) external onlyOwner {
        httpTtl = ttl;
    }

    /// @notice Transfer ownership.
    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }

    // ----------------------------------------------------------------------------------
    // Fee funding
    // ----------------------------------------------------------------------------------

    /// @notice Deposit RITUAL into the RitualWallet, credited to THIS contract, which is
    ///         the `payer` for scheduled async calls. Send value with this call.
    /// @param lockDuration Number of blocks to lock the deposit.
    function depositForFees(uint256 lockDuration) external payable {
        IRitualWallet(RITUAL_WALLET).deposit{value: msg.value}(lockDuration);
        emit FeesDeposited(msg.sender, msg.value, lockDuration);
    }

    /// @notice This contract's locked RitualWallet balance.
    function feeBalance() external view returns (uint256) {
        return IRitualWallet(RITUAL_WALLET).balanceOf(address(this));
    }

    // ----------------------------------------------------------------------------------
    // Scheduling
    // ----------------------------------------------------------------------------------

    /**
     * @notice Start a recurring schedule that records the ETH price every `frequency` blocks.
     * @dev    `frequency * numCalls` must be <= 10_000 (MAX_LIFESPAN). The scheduler TTL must
     *         cover trigger drift + async settlement; size it generously (e.g. 200).
     * @param startDelay   Blocks from now until the first execution.
     * @param numCalls     Number of recordings.
     * @param frequency    Blocks between recordings.
     * @param gasLimit     Gas budget per scheduled callback.
     * @param maxFeePerGas Max fee per gas for scheduled executions.
     * @param schedulerTtl Drift+settlement window (blocks) for each execution. Max 500.
     */
    function startSchedule(
        uint32 startDelay,
        uint32 numCalls,
        uint32 frequency,
        uint32 gasLimit,
        uint256 maxFeePerGas,
        uint32 schedulerTtl
    ) external onlyOwner returns (uint256 callId) {
        if (httpExecutor == address(0)) revert ExecutorNotSet();
        if (bytes(apiUrl).length == 0) revert UrlNotSet();

        // First param after the selector MUST be a uint256 — the Scheduler overwrites
        // bytes 4..35 of the calldata with the real executionIndex at execution time.
        bytes memory data = abi.encodeWithSelector(this.recordPrice.selector, uint256(0));

        callId = scheduler.schedule(
            data,
            gasLimit,
            uint32(block.number) + startDelay,
            numCalls,
            frequency,
            schedulerTtl,
            maxFeePerGas,
            0, // maxPriorityFeePerGas
            0, // value forwarded per call (HTTP fee comes from RitualWallet, not msg.value)
            address(this) // payer — this contract's RitualWallet balance funds executions
        );

        activeScheduleId = callId;
        emit ScheduleStarted(callId, uint32(block.number) + startDelay, numCalls, frequency);
    }

    /// @notice Cancel the active recurring schedule.
    function cancelSchedule() external onlyOwner {
        uint256 id = activeScheduleId;
        if (id == 0) revert NoActiveSchedule();
        scheduler.cancel(id);
        activeScheduleId = 0;
        emit ScheduleCancelled(id);
    }

    // ----------------------------------------------------------------------------------
    // Recording
    // ----------------------------------------------------------------------------------

    /// @notice Scheduled callback: fetch and record the current ETH price.
    /// @param executionIndex Injected by the Scheduler (the dummy 0 is overwritten).
    function recordPrice(uint256 executionIndex) external onlyScheduler {
        _fetchAndRecord(uint64(executionIndex));
    }

    /// @notice Owner-triggered immediate recording (useful for smoke tests).
    function triggerNow() external onlyOwner {
        if (httpExecutor == address(0)) revert ExecutorNotSet();
        if (bytes(apiUrl).length == 0) revert UrlNotSet();
        _fetchAndRecord(MANUAL_INDEX);
    }

    /// @dev Calls the HTTP precompile, decodes the response, parses the price, and stores it.
    function _fetchAndRecord(uint64 executionIndex) internal {
        string[] memory headerKeys = new string[](1);
        string[] memory headerValues = new string[](1);
        headerKeys[0] = "Accept";
        headerValues[0] = "application/json";

        // HTTP precompile request ABI (13 fields). GET, no secrets, no encryption.
        bytes memory input = abi.encode(
            httpExecutor, // executor
            new bytes[](0), // encryptedSecrets
            httpTtl, // ttl
            new bytes[](0), // secretSignatures
            bytes(""), // userPublicKey
            apiUrl, // url
            uint8(1), // method: GET
            headerKeys, // header keys
            headerValues, // header values
            bytes(""), // body
            uint256(0), // dkmsKeyIndex
            uint8(0), // dkmsKeyFormat
            false // piiEnabled
        );

        (bool success, bytes memory rawOutput) = HTTP_PRECOMPILE.call(input);
        if (!success) revert PrecompileCallFailed();

        // Async envelope: (simmedInput, actualOutput). actualOutput is empty during
        // simulation (executor hasn't run); skip storing in that case.
        (, bytes memory actualOutput) = abi.decode(rawOutput, (bytes, bytes));
        if (actualOutput.length == 0) {
            return;
        }

        (uint16 status,,, bytes memory body, string memory errorMessage) =
            abi.decode(actualOutput, (uint16, string[], string[], bytes, string));

        if (bytes(errorMessage).length > 0) {
            _store(executionIndex, 0, errorMessage, false);
            emit RecordFailed(executionIndex, status, errorMessage);
            return;
        }
        if (status != 200) {
            _store(executionIndex, 0, "non-200", false);
            emit RecordFailed(executionIndex, status, "non-200");
            return;
        }

        (bytes memory amount, bool found) = _extractAmount(body);
        if (!found) {
            _store(executionIndex, 0, "key-not-found", false);
            emit RecordFailed(executionIndex, status, "key-not-found");
            return;
        }

        (uint256 priceE8, bool parsed) = _parseFixedE8(amount);
        if (!parsed) {
            _store(executionIndex, 0, string(amount), false);
            emit RecordFailed(executionIndex, status, "parse-failed");
            return;
        }

        _store(executionIndex, priceE8, string(amount), true);
        emit PriceRecorded(executionIndex, priceE8, string(amount), uint64(block.timestamp));
    }

    function _store(uint64 executionIndex, uint256 priceE8, string memory rawAmount, bool ok) internal {
        history.push(
            PriceRecord({
                priceE8: priceE8,
                timestamp: uint64(block.timestamp),
                blockNumber: uint64(block.number),
                executionIndex: executionIndex,
                success: ok,
                rawAmount: rawAmount
            })
        );
    }

    // ----------------------------------------------------------------------------------
    // Views
    // ----------------------------------------------------------------------------------

    /// @notice Number of records stored.
    function historyLength() external view returns (uint256) {
        return history.length;
    }

    /// @notice The most recent record. Reverts if none exist.
    function latest() external view returns (PriceRecord memory) {
        require(history.length > 0, "no records");
        return history[history.length - 1];
    }

    /// @notice The most recent successfully-parsed price (E8), and whether one exists.
    function latestPriceE8() external view returns (uint256 priceE8, bool exists) {
        for (uint256 i = history.length; i > 0; i--) {
            if (history[i - 1].success) {
                return (history[i - 1].priceE8, true);
            }
        }
        return (0, false);
    }

    /// @notice Return a window of records [start, start+count).
    function getRecords(uint256 start, uint256 count) external view returns (PriceRecord[] memory out) {
        uint256 len = history.length;
        if (start >= len) return new PriceRecord[](0);
        uint256 end = start + count;
        if (end > len) end = len;
        out = new PriceRecord[](end - start);
        for (uint256 i = start; i < end; i++) {
            out[i - start] = history[i];
        }
    }

    // ----------------------------------------------------------------------------------
    // Pure parsing helpers (in-contract JSON number extraction)
    // ----------------------------------------------------------------------------------

    /// @dev Extract the decimal value of `"<priceJsonKey>": <number|"number">` from `body`.
    function _extractAmount(bytes memory body) internal view returns (bytes memory amount, bool ok) {
        bytes memory needle = abi.encodePacked('"', priceJsonKey, '"');
        int256 idx = _indexOf(body, needle);
        if (idx < 0) return ("", false);

        uint256 p = uint256(idx) + needle.length;

        // Advance to the ':' that separates key and value.
        while (p < body.length && uint8(body[p]) != 0x3a) {
            p++;
        }
        if (p >= body.length) return ("", false);
        p++; // skip ':'

        // Skip whitespace and an optional opening quote.
        while (p < body.length) {
            uint8 c = uint8(body[p]);
            if (c == 0x20 || c == 0x09 || c == 0x0a || c == 0x0d || c == 0x22) {
                p++;
            } else {
                break;
            }
        }

        // Collect digits and a single decimal point.
        uint256 startPos = p;
        while (p < body.length) {
            uint8 c = uint8(body[p]);
            if ((c >= 0x30 && c <= 0x39) || c == 0x2e) {
                p++;
            } else {
                break;
            }
        }
        if (p == startPos) return ("", false);

        amount = new bytes(p - startPos);
        for (uint256 k = 0; k < p - startPos; k++) {
            amount[k] = body[startPos + k];
        }
        ok = true;
    }

    /// @dev Parse a decimal string (e.g. "3456.78") into a uint scaled by 1e8.
    ///      Truncates beyond 8 fractional digits. Returns ok=false on any invalid char.
    function _parseFixedE8(bytes memory s) internal pure returns (uint256 value, bool ok) {
        if (s.length == 0) return (0, false);

        uint256 intPart = 0;
        uint256 i = 0;
        bool sawDigit = false;

        // Integer part.
        while (i < s.length && uint8(s[i]) != 0x2e) {
            uint8 c = uint8(s[i]);
            if (c < 0x30 || c > 0x39) return (0, false);
            intPart = intPart * 10 + (c - 0x30);
            sawDigit = true;
            i++;
        }

        uint256 frac = 0;
        uint256 fracDigits = 0;

        if (i < s.length && uint8(s[i]) == 0x2e) {
            i++; // skip '.'
            while (i < s.length && fracDigits < PRICE_DECIMALS) {
                uint8 c = uint8(s[i]);
                if (c < 0x30 || c > 0x39) return (0, false);
                frac = frac * 10 + (c - 0x30);
                fracDigits++;
                sawDigit = true;
                i++;
            }
            // Validate (and truncate) any remaining fractional digits.
            while (i < s.length) {
                uint8 c = uint8(s[i]);
                if (c < 0x30 || c > 0x39) return (0, false);
                i++;
            }
        }

        if (!sawDigit) return (0, false);

        // Scale the fractional part up to 8 decimals.
        while (fracDigits < PRICE_DECIMALS) {
            frac *= 10;
            fracDigits++;
        }

        value = intPart * PRICE_SCALE + frac;
        ok = true;
    }

    /// @dev First index of `needle` in `hay`, or -1.
    function _indexOf(bytes memory hay, bytes memory needle) internal pure returns (int256) {
        uint256 nlen = needle.length;
        if (nlen == 0 || hay.length < nlen) return -1;
        uint256 last = hay.length - nlen;
        for (uint256 i = 0; i <= last; i++) {
            bool matched = true;
            for (uint256 j = 0; j < nlen; j++) {
                if (hay[i + j] != needle[j]) {
                    matched = false;
                    break;
                }
            }
            if (matched) return int256(i);
        }
        return -1;
    }

    receive() external payable {}
}
