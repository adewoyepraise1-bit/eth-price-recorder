// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test, console} from "forge-std/Test.sol";
import {ETHPriceRecorder} from "../src/ETHPriceRecorder.sol";

/// @dev Test harness exposing internal pure/view parsers.
contract Harness is ETHPriceRecorder {
    constructor(address _scheduler) ETHPriceRecorder(_scheduler) {}

    function extractAmount(bytes memory body) external view returns (bytes memory, bool) {
        return _extractAmount(body);
    }

    function parseFixedE8(bytes memory s) external pure returns (uint256, bool) {
        return _parseFixedE8(s);
    }

    function indexOf(bytes memory hay, bytes memory needle) external pure returns (int256) {
        return _indexOf(hay, needle);
    }
}

contract ETHPriceRecorderTest is Test {
    address constant HTTP_PRECOMPILE = 0x0000000000000000000000000000000000000801;
    address constant EXECUTOR = address(0xBEEF);

    Harness internal h;
    ETHPriceRecorder internal rec;

    // In this test, the test contract acts as both owner (deployer) and scheduler.
    function setUp() public {
        h = new Harness(address(this));
        rec = new ETHPriceRecorder(address(this));
        rec.configure(EXECUTOR, "https://api.coinbase.com/v2/prices/ETH-USD/spot", "amount");
    }

    // ---- parsing: _parseFixedE8 ----

    function test_ParseInteger() public view {
        (uint256 v, bool ok) = h.parseFixedE8(bytes("3456"));
        assertTrue(ok);
        assertEq(v, 3456 * 1e8);
    }

    function test_ParseDecimal() public view {
        (uint256 v, bool ok) = h.parseFixedE8(bytes("3456.78"));
        assertTrue(ok);
        assertEq(v, 345678000000); // 3456.78 * 1e8
    }

    function test_ParseFullPrecision() public view {
        (uint256 v, bool ok) = h.parseFixedE8(bytes("1.23456789")); // 9 fractional digits
        assertTrue(ok);
        assertEq(v, 123456789); // truncated to 8 decimals
    }

    function test_ParseTrailingZeros() public view {
        (uint256 v, bool ok) = h.parseFixedE8(bytes("0.5"));
        assertTrue(ok);
        assertEq(v, 50000000);
    }

    function test_ParseRejectsGarbage() public view {
        (, bool ok) = h.parseFixedE8(bytes("12a.5"));
        assertFalse(ok);
    }

    function test_ParseRejectsEmpty() public view {
        (, bool ok) = h.parseFixedE8(bytes(""));
        assertFalse(ok);
    }

    // ---- extraction: _extractAmount ----

    function test_ExtractCoinbaseShape() public view {
        bytes memory body = bytes('{"data":{"amount":"3456.78","base":"ETH","currency":"USD"}}');
        (bytes memory amount, bool ok) = h.extractAmount(body);
        assertTrue(ok);
        assertEq(string(amount), "3456.78");
    }

    function test_ExtractUnquotedNumber() public view {
        // priceJsonKey defaults to "amount" on the harness (set in constructor).
        bytes memory body = bytes('{"amount": 1234.5 }');
        (bytes memory amount, bool ok) = h.extractAmount(body);
        assertTrue(ok);
        assertEq(string(amount), "1234.5");
    }

    function test_ExtractMissingKey() public view {
        bytes memory body = bytes('{"price":"100"}');
        (, bool ok) = h.extractAmount(body);
        assertFalse(ok);
    }

    function test_IndexOf() public view {
        assertEq(h.indexOf(bytes("hello world"), bytes("world")), int256(6));
        assertEq(h.indexOf(bytes("hello"), bytes("xyz")), int256(-1));
    }

    // ---- end-to-end recordPrice with a mocked HTTP precompile ----

    function _mockHttp(uint16 status, string memory jsonBody, string memory errorMessage) internal {
        bytes memory actualOutput =
            abi.encode(status, new string[](0), new string[](0), bytes(jsonBody), errorMessage);
        bytes memory envelope = abi.encode(bytes(""), actualOutput);
        bytes memory anyCalldata = new bytes(0);
        vm.mockCall(HTTP_PRECOMPILE, anyCalldata, envelope);
    }

    function test_RecordPriceSuccess() public {
        _mockHttp(200, '{"data":{"amount":"3456.78","currency":"USD"}}', "");

        // msg.sender == address(this) == scheduler
        rec.recordPrice(7);

        assertEq(rec.historyLength(), 1);
        ETHPriceRecorder.PriceRecord memory r = rec.latest();
        assertTrue(r.success);
        assertEq(r.priceE8, 345678000000);
        assertEq(r.executionIndex, 7);
        assertEq(r.rawAmount, "3456.78");

        (uint256 p, bool exists) = rec.latestPriceE8();
        assertTrue(exists);
        assertEq(p, 345678000000);
    }

    function test_RecordPriceHttpError() public {
        _mockHttp(0, "", "timeout");
        rec.recordPrice(1);

        ETHPriceRecorder.PriceRecord memory r = rec.latest();
        assertFalse(r.success);
        assertEq(r.priceE8, 0);
        assertEq(r.rawAmount, "timeout");
    }

    function test_RecordPriceNon200() public {
        _mockHttp(429, '{"error":"rate limited"}', "");
        rec.recordPrice(2);

        ETHPriceRecorder.PriceRecord memory r = rec.latest();
        assertFalse(r.success);
        assertEq(r.rawAmount, "non-200");
    }

    function test_RecordPriceKeyMissing() public {
        _mockHttp(200, '{"data":{"price":"100"}}', "");
        rec.recordPrice(3);

        ETHPriceRecorder.PriceRecord memory r = rec.latest();
        assertFalse(r.success);
        assertEq(r.rawAmount, "key-not-found");
    }

    function test_SimulationOutputSkipped() public {
        // Empty actualOutput simulates eth_call (executor hasn't run): nothing stored.
        bytes memory envelope = abi.encode(bytes("simmed"), bytes(""));
        bytes memory anyCalldata = new bytes(0);
        vm.mockCall(HTTP_PRECOMPILE, anyCalldata, envelope);
        rec.recordPrice(0);
        assertEq(rec.historyLength(), 0);
    }

    // ---- access control ----

    function test_OnlySchedulerCanRecord() public {
        vm.prank(address(0xABCD));
        vm.expectRevert(ETHPriceRecorder.NotScheduler.selector);
        rec.recordPrice(0);
    }

    function test_OnlyOwnerCanConfigure() public {
        vm.prank(address(0xABCD));
        vm.expectRevert(ETHPriceRecorder.NotOwner.selector);
        rec.configure(EXECUTOR, "https://x", "amount");
    }

    function test_TriggerNowRequiresConfig() public {
        ETHPriceRecorder fresh = new ETHPriceRecorder(address(this));
        vm.expectRevert(ETHPriceRecorder.ExecutorNotSet.selector);
        fresh.triggerNow();
    }
}
