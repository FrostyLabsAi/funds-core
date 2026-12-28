// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Test} from 'forge-std/Test.sol';
import {ListNewAssets} from '../../script/listings/ListNewAssets.s.sol';
import {NewListings} from '../../script/listings/NewListings.sol';
import {Release} from '../../script/release/Release.sol';
import {B20LocalStandIns} from '../../script/release/B20LocalStandIn.sol';
import {IPolicy} from '../../src/interfaces/IPolicy.sol';
import {AggregatorV3Interface} from '../../src/interfaces/AggregatorV3Interface.sol';
import {IConcentratedPool} from '../../src/interfaces/external/IConcentratedPool.sol';
import {B20PoolPriceAdapter} from '../../src/pricing/B20PoolPriceAdapter.sol';
import {PoolPriceRegistrar} from '../../src/pricing/PoolPriceRegistrar.sol';
import {TickMath} from '../../src/libraries/TickMath.sol';
import {PoolPriceMath} from '../../src/libraries/PoolPriceMath.sol';

/// @notice The 2026-11-26 Coinbase stocks priced from their own pools with no liquidity rule (deployments/
///         listings-2026-11-26.json, `.b20PoolStocks`), on the live release at a block before any of that file was sent.
///         At this block the registrar refuses GMEc's pool with "$206 of liquidity" while the pool holds about $105k a
///         side. ListNewAssets' own steps run as the registrar's owner. Coinbase stock tokens are stand-ins holding the
///         real decimals and multiplier.
///         Run: BASE_MAINNET_RPC=<archive url> forge test --match-path test/fork/B20PoolListingFork.t.sol -vv
contract B20PoolListingForkTest is Test, ListNewAssets {
	/// @dev 2026-11-26 22:44 UTC.
	uint256 internal constant FORK_BLOCK = 62_713_333;
	string internal constant LIST_PATH = 'deployments/listings-2026-11-26.json';
	address internal constant DEPLOYER = 0xaE51f2EfE70e57b994BE8F7f97C4dC824c51802a;
	address internal constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
	address internal constant GMEC = 0xb2000000000000000000007790ed6E48e06eD935;
	address internal constant GMEC_POOL = 0xe1199A8B3cC490e2538AdBD24c4853f78Cbcaa07;
	uint256 internal constant STOCKS = 14;

	bool internal forked;
	Release.Deployed internal d;
	string internal list;

	function setUp() public {
		string memory rpc = vm.envOr('BASE_MAINNET_RPC', string(''));
		if (bytes(rpc).length == 0) return;
		vm.createSelectFork(rpc, vm.envOr('BASE_FORK_BLOCK', FORK_BLOCK));
		forked = true;
		d = _read(vm.readFile(RELEASE_PATH));
		list = vm.readFile(LIST_PATH);
		B20LocalStandIns.standIn(_tokens(list, '.verantaStocks'));
		B20LocalStandIns.standIn(_tokens(list, '.poolPriced'));
		B20LocalStandIns.standIn(_officialB20(list, '.b20PoolStocks'));
	}

	/// @dev The script's listing steps as the owner sends them. External, so a test can expect its revert.
	function listAsOwner() external {
		vm.startPrank(DEPLOYER);
		_list(d, list);
		vm.stopPrank();
	}

	/// @dev Every pool's history reserved, and half an hour on: what the helper's history step and the wait before `run()` leave. The
	///      reserved size is written into each pool's slot0 answer, not grown for real: a fork loads every grown slot
	///      from the RPC (test_growingHistory grows ten, on one pool).
	function _ready() internal {
		for (uint256 i; i < STOCKS; ++i) {
			address pool = vm.parseJsonAddress(list, string.concat('.b20PoolStocks[', vm.toString(i), '].pool'));
			(bool ok, bytes memory data) = pool.staticcall(abi.encodeWithSignature('slot0()'));
			require(ok, 'slot0');
			(uint160 sqrtPriceX96, int24 tick, uint16 index, uint16 cardinality,, bool unlocked) =
				abi.decode(data, (uint160, int24, uint16, uint16, uint16, bool));
			vm.mockCall(pool, abi.encodeWithSignature('slot0()'), abi.encode(sqrtPriceX96, tick, index, cardinality, uint16(2000), unlocked));
		}
		vm.warp(block.timestamp + 31 minutes);
	}

	/// @dev USD (18 decimals) per whole token at the pool's price right now.
	function _spot(address token, address pool) internal view returns (uint256) {
		(bool ok, bytes memory data) = pool.staticcall(abi.encodeWithSignature('slot0()'));
		require(ok, 'slot0');
		(, int24 tick) = abi.decode(data, (uint160, int24));
		B20PoolPriceAdapter adapter = B20PoolPriceAdapter(_aggregator(token));
		return PoolPriceMath.usdPerAssetAtSqrtP(
			TickMath.getSqrtRatioAtTick(tick), adapter.tokenIsToken0(), adapter.tokenDecimals(), 6, d.valueInterpreter.calcUsdRate(USDC)
		);
	}

	function _aggregator(address token) internal view returns (address aggregator) {
		(aggregator,,,) = d.valueInterpreter.getAssetInfo(token);
	}

	// ─── the case it was built for ───────────────────────────────────────────────

	function test_theRegistrarRefusesGmeAtThisBlock_withTheMoneyInThePool() public {
		if (!forked) return;
		(bool ok, bytes memory data) = USDC.staticcall(abi.encodeWithSignature('balanceOf(address)', GMEC_POOL));
		assertTrue(ok);
		assertGt(abi.decode(data, (uint256)), 100_000e6, 'over $100k of USDC in the pool');

		vm.expectPartialRevert(PoolPriceRegistrar.NotEnoughLiquidity.selector);
		d.registrar.register(GMEC, GMEC_POOL);
	}

	function test_gme_pricesAtItsPool_andIsNoLongTailToken() public {
		if (!forked) return;
		_ready();
		this.listAsOwner();

		(address aggregator, uint32 heartbeat, uint8 assetDecimals, uint8 rateDecimals) = d.valueInterpreter.getAssetInfo(GMEC);
		B20PoolPriceAdapter adapter = B20PoolPriceAdapter(aggregator);
		assertEq(adapter.pool(), GMEC_POOL);
		assertEq(adapter.token(), GMEC);
		assertEq(adapter.quoteAsset(), USDC);
		assertEq(adapter.tokenDecimals(), 8);
		assertEq(heartbeat, 1 hours);
		assertEq(assetDecimals, 8);
		assertEq(rateDecimals, 18);

		uint256 rate = d.valueInterpreter.calcUsdRate(GMEC);
		// GME closed at $26.78 on Veranta's feed the day before; the pool rested at $26.78 for these 30 minutes
		assertApproxEqRel(rate, 26.78e18, 0.01e18, 'GME at about $26.78');
		assertApproxEqRel(rate, _spot(GMEC, GMEC_POOL), 0.01e18, 'and at its pool');

		(int256 min, int256 max) = d.valueInterpreter.answerBounds(GMEC);
		(, int256 answer,,,) = AggregatorV3Interface(aggregator).latestRoundData();
		assertEq(min, answer / 3, 'band floor');
		assertEq(max, answer * 3, 'band ceiling');

		// not one of the registrar's: no buy floor, no sale-at-the-floor rule, and a fund doesn't count it long-tail
		assertEq(d.registrar.poolPricedAdapter(GMEC), address(0));
		address[] memory none = new address[](0);
		uint256[] memory noAmounts = new uint256[](0);
		address[] memory incoming = new address[](1);
		incoming[0] = GMEC;
		uint256[] memory amounts = new uint256[](1);
		amounts[0] = 1e8;
		// the release's own policy (the record's address: ReleaseSteps reads only what a listing needs)
		IPolicy policy = IPolicy(vm.parseJsonAddress(vm.readFile(RELEASE_PATH), '.minPoolLiquidityPolicy'));
		policy.validate(IPolicy.PolicyHook.PostCallOnIntegration, abi.encode(address(0), none, noAmounts, incoming, amounts));
		policy.validate(IPolicy.PolicyHook.PostCallOnIntegration, abi.encode(address(0), incoming, amounts, none, noAmounts));
	}

	// ─── every stock of the list ─────────────────────────────────────────────────

	function test_everyStock_pricesWithinTwoPercentOfItsPool() public {
		if (!forked) return;
		_ready();
		this.listAsOwner();
		for (uint256 i; i < STOCKS; ++i) {
			string memory at = string.concat('.b20PoolStocks[', vm.toString(i), ']');
			address token = vm.parseJsonAddress(list, string.concat(at, '.token'));
			address pool = vm.parseJsonAddress(list, string.concat(at, '.pool'));
			string memory symbol = vm.parseJsonString(list, string.concat(at, '.symbol'));
			assertTrue(d.valueInterpreter.isSupportedAsset(token), symbol);
			uint256 rate = d.valueInterpreter.calcUsdRate(token);
			emit log_named_decimal_uint(symbol, rate, 18);
			assertGt(rate, 1e18, symbol);
			assertLt(rate, 2_000e18, symbol);
			assertApproxEqRel(rate, _spot(token, pool), 0.02e18, symbol);
		}
		assertFalse(vm.keyExistsJson(list, string.concat('.b20PoolStocks[', vm.toString(STOCKS), ']')), 'the list holds exactly these');
	}

	function test_aStockWaits_untilItsHistoryIsGrownAndCoversTheWindow() public {
		if (!forked) return;
		// nothing grown: nothing listed, nothing reverts, and the rest of the list still goes through
		this.listAsOwner();
		assertFalse(d.valueInterpreter.isSupportedAsset(GMEC), 'not listed before its history is grown');
		assertTrue(d.valueInterpreter.isSupportedAsset(vm.parseJsonAddress(list, '.verantaStocks[0].token')), 'the Veranta stocks are');

		_ready();
		this.listAsOwner();
		assertTrue(d.valueInterpreter.isSupportedAsset(GMEC), 'listed once it is');
	}

	/// The real pool's own history call, as the helper sends it (ten slots here: a fork loads each grown slot from the RPC).
	function test_growingHistory_onTheRealPool_isWhatTheListingReads() public {
		if (!forked) return;
		(uint256 age, uint16 before) = NewListings.history(GMEC_POOL);
		assertEq(before, 900, 'reserved at this block');
		assertGt(age, 30 minutes, 'and it remembers over half an hour');
		IConcentratedPool(GMEC_POOL).increaseObservationCardinalityNext(before + 10);
		(, uint16 grown) = NewListings.history(GMEC_POOL);
		assertEq(grown, before + 10);
	}

	function test_aSecondRunListsNothingAndLeavesTheBand() public {
		if (!forked) return;
		_ready();
		this.listAsOwner();
		address aggregator = _aggregator(GMEC);
		(int256 min, int256 max) = d.valueInterpreter.answerBounds(GMEC);

		vm.warp(block.timestamp + 1 hours);
		this.listAsOwner();
		assertEq(_aggregator(GMEC), aggregator, 'the same adapter');
		(int256 minAfter, int256 maxAfter) = d.valueInterpreter.answerBounds(GMEC);
		assertEq(minAfter, min);
		assertEq(maxAfter, max);
	}

	function test_aStockSomeoneElsePricedStopsTheRun() public {
		if (!forked) return;
		_ready();
		// KOc's pool passes the registrar at times, and `register` is open to anyone
		address ko = vm.parseJsonAddress(list, '.b20PoolStocks[0].token');
		address koPool = vm.parseJsonAddress(list, '.b20PoolStocks[0].pool');
		vm.prank(DEPLOYER);
		address theirs = d.registrar.setPool(ko, koPool);

		vm.expectRevert(abi.encodeWithSelector(NewListings.PricedAnotherWay.selector, ko, theirs));
		this.listAsOwner();
	}

	function test_onlyOfficialB20TokensMayUseIt() public {
		if (!forked) return;
		// a fresh fork: setUp's stand-ins replaced the stock tokens' code
		vm.createSelectFork(vm.envString('BASE_MAINNET_RPC'), FORK_BLOCK);
		assertEq(_officialB20(vm.readFile(LIST_PATH), '.b20PoolStocks').length, STOCKS);
		string memory bad = string.concat('{"b20PoolStocks":[{"symbol":"USDC","token":"', vm.toString(USDC), '","pool":"', vm.toString(GMEC_POOL), '"}]}');
		vm.expectRevert(bytes('not an official B20 token'));
		this.officialB20(bad);
	}

	function officialB20(string memory json) external view returns (address[] memory) {
		return _officialB20(json, '.b20PoolStocks');
	}
}
