// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Test} from 'forge-std/Test.sol';
import {Clones} from '@openzeppelin/contracts/proxy/Clones.sol';
import {ValueInterpreter} from '../src/core/ValueInterpreter.sol';
import {IValueInterpreter} from '../src/interfaces/IValueInterpreter.sol';
import {IPoolPriceAdapter} from '../src/interfaces/IPoolPriceAdapter.sol';
import {B20PoolPriceAdapter} from '../src/pricing/B20PoolPriceAdapter.sol';
import {ConcentratedPoolPriceAdapter} from '../src/pricing/ConcentratedPoolPriceAdapter.sol';
import {MockERC20, MockAggregator} from './utils/Mocks.sol';
import {ScriptedCLPool} from './utils/PoolPriceMocks.sol';

/// @notice B20PoolPriceAdapter: a Coinbase stock's 30-minute price from its own pool, with no liquidity rule (founder
///         2026-11-26). The figures are GMEc/USDC's on Base that day: the price rested at tick 13175 ($26.78) with dust
///         active there, about $105k a side in bands beside it, and the registrar's adapter read $206.
contract B20PoolPriceAdapterTest is Test {
	ValueInterpreter internal vi;
	MockERC20 internal usdc;
	MockAggregator internal usdcFeed;
	address internal admin = makeAddr('admin');

	/// @dev 1.0001^-13175 raw USDC (6 decimals) per raw GMEc (8 decimals) = $26.78216167… a share (computed apart, 60 digits).
	int24 internal constant GME_TICK = -13175;
	int256 internal constant GME_PRICE = 26_782161670657116631;
	/// @dev What was active where the price rested: the dust the registrar's adapter read as $206.
	uint128 internal constant DUST = 398_400_000;

	function setUp() public {
		vm.warp(30 days);
		vi = new ValueInterpreter(admin);
		usdc = new MockERC20('USD Coin', 'USDC', 6);
		usdcFeed = new MockAggregator(8, 1e8);
		vm.prank(admin);
		vi.addPrimitive(address(usdc), address(usdcFeed), 25 hours);
	}

	// ─── helpers ─────────────────────────────────────────────────────────────────

	function _stock() internal returns (MockERC20) {
		return new MockERC20('GameStop Corp.', 'GMEc', 8);
	}

	/// @dev The stock's pool against USDC with 2 days of history, resting at GME's tick with only dust active.
	function _pool(MockERC20 stock) internal returns (ScriptedCLPool pool) {
		pool = new ScriptedCLPool(address(stock), address(usdc), address(this), 500, 10);
		pool.setHistory(2 days);
		pool.setOracle(_tickFor(pool, stock, GME_TICK), DUST);
	}

	function _adapter(ScriptedCLPool pool, MockERC20 stock) internal returns (B20PoolPriceAdapter) {
		return new B20PoolPriceAdapter(IValueInterpreter(address(vi)), address(pool), address(stock), stock.decimals(), 'GMEc / USD (pool)');
	}

	/// @dev token1/token0 = 1.0001^tick, so a stock that is token1 flips the sign.
	function _tickFor(ScriptedCLPool pool, MockERC20 stock, int24 stockIsToken0Tick) internal view returns (int24) {
		return pool.token0() == address(stock) ? stockIsToken0Tick : -stockIsToken0Tick;
	}

	function _answer(B20PoolPriceAdapter adapter) internal view returns (int256 answer) {
		(, answer,,,) = adapter.latestRoundData();
	}

	/// @dev The registrar's adapter on the same pool, for the side-by-side.
	function _registrarAdapter(ScriptedCLPool pool, MockERC20 stock) internal returns (IPoolPriceAdapter) {
		bool stockIsToken0 = pool.token0() == address(stock);
		bytes memory args = abi.encode(
			IPoolPriceAdapter.Config({
				valueInterpreter: IValueInterpreter(address(vi)),
				pool: address(pool),
				asset: address(stock),
				quoteAsset: address(usdc),
				assetIsToken0: stockIsToken0,
				assetDecimals: stock.decimals(),
				quoteDecimals: 6
			})
		);
		return IPoolPriceAdapter(Clones.cloneWithImmutableArgs(address(new ConcentratedPoolPriceAdapter()), args));
	}

	// ─── the price ───────────────────────────────────────────────────────────────

	function test_pricesTheStockAtThePoolsWindowTick() public {
		MockERC20 gme = _stock();
		assertApproxEqRel(_answer(_adapter(_pool(gme), gme)), GME_PRICE, 1e9);
	}

	/// The reason this adapter exists: dust where the price rests, the money in bands beside it. The registrar's adapter
	/// values the stock at 1 wei and counts $206 of liquidity; this one answers the pool's price.
	function test_pricesWhereTheRegistrarsAdapterReadsNothing() public {
		MockERC20 gme = _stock();
		ScriptedCLPool pool = _pool(gme);
		usdc.mint(address(pool), 105_009e6);

		IPoolPriceAdapter registrars = _registrarAdapter(pool, gme);
		(, int256 floored,,,) = registrars.latestRoundData();
		assertEq(floored, 1, 'the registrar\'s adapter: 1 wei');
		assertApproxEqAbs(registrars.liquidityUsd(), 206e18, 1e18, 'and $206 of liquidity');

		assertApproxEqRel(_answer(_adapter(pool, gme)), GME_PRICE, 1e9);
	}

	function test_readsNoBalanceAndNoLiquidity() public {
		MockERC20 gme = _stock();
		ScriptedCLPool pool = _pool(gme);
		B20PoolPriceAdapter adapter = _adapter(pool, gme);
		int256 before = _answer(adapter);

		// no USDC in the pool at all, and a single unit of liquidity active
		pool.setOracle(_tickFor(pool, gme, GME_TICK), 1);
		assertEq(usdc.balanceOf(address(pool)), 0);
		assertEq(_answer(adapter), before);
	}

	function test_pricesInUsdThroughTheQuoteTokensPrice() public {
		MockERC20 gme = _stock();
		B20PoolPriceAdapter adapter = _adapter(_pool(gme), gme);
		usdcFeed.setAnswer(0.99e8);
		assertApproxEqRel(_answer(adapter), GME_PRICE * 99 / 100, 1e9);
	}

	function test_usesThirtyMinutesWhenThePoolRemembersMore() public {
		MockERC20 gme = _stock();
		ScriptedCLPool pool = _pool(gme);
		// $26.78 over the last 30 minutes, ten times that before
		pool.setOlderTick(_tickFor(pool, gme, GME_TICK + 23028), 30 minutes);
		assertApproxEqRel(_answer(_adapter(pool, gme)), GME_PRICE, 1e9);
	}

	// ─── a pushed price: the median of five 6-minute slices ─────────────────────

	/// @dev The pool at GME's price, pushed to `tick` for the last `seconds_`.
	function _pushed(int24 tick, uint32 seconds_) internal returns (B20PoolPriceAdapter) {
		MockERC20 gme = _stock();
		ScriptedCLPool pool = _pool(gme);
		pool.setOracle(_tickFor(pool, gme, tick), DUST);
		pool.setOlderTick(_tickFor(pool, gme, GME_TICK), seconds_);
		return _adapter(pool, gme);
	}

	function test_aPushOfAMinuteLeavesThePrice() public {
		assertApproxEqRel(_answer(_pushed(GME_TICK + 10_000, 60)), GME_PRICE, 1e9);
		assertApproxEqRel(_answer(_pushed(GME_TICK - 10_000, 60)), GME_PRICE, 1e9);
	}

	/// Two slices pushed, the third still at the price: the median is the price, both ways.
	function test_aPushUnderTwelveMinutesLeavesThePrice() public {
		assertApproxEqRel(_answer(_pushed(GME_TICK + 10_000, 719)), GME_PRICE, 1e9);
		assertApproxEqRel(_answer(_pushed(GME_TICK - 10_000, 719)), GME_PRICE, 1e9);
	}

	/// The limit of any pool price, and with no liquidity rule nothing else stands behind it: a push that holds into a
	/// third slice moves the answer. One second into that slice moves its mean by 10,000 / 360 ticks.
	function test_aPushHeldOverTwelveMinutesMovesThePrice() public {
		int256 up = _answer(_pushed(GME_TICK + 10_000, 721));
		assertGt(up, GME_PRICE);
		// 27 ticks up (10,000 / 360, rounded toward −∞ on the stock's side it is quoted from)
		assertApproxEqRel(up, GME_PRICE * 10027 / 10000, 2e15);

		// held through three whole slices, the answer is the pushed price: 1.0001^10000 = 2.7181…
		assertApproxEqRel(_answer(_pushed(GME_TICK + 10_000, 18 minutes)), GME_PRICE * 27181 / 10000, 1e14);
	}

	/// The third slice holds one pushed second: its mean is 10,000 / 360 = 27.8 ticks under the rest, and it is the median.
	/// Rounded toward −∞ (Uniswap's OracleLibrary) that is 28 ticks, not 27: 1.0001^28 = 1.00280378…
	function test_meanTickRoundsTowardNegativeInfinity() public {
		MockERC20 gme = _stock();
		ScriptedCLPool pool = _pool(gme);
		int24 rest = _tickFor(pool, gme, GME_TICK); // the pool's own tick, whichever side the stock is on
		pool.setOracle(rest - 10_000, DUST);
		pool.setOlderTick(rest, 721);
		int256 answer = _answer(_adapter(pool, gme));

		// a lower pool tick is a lower price with the stock as token0 and a higher one with it as token1
		int256 expected = pool.token0() == address(gme)
			? GME_PRICE * 1e18 / 1_002803783278048483
			: GME_PRICE * 1_002803783278048483 / 1e18;
		assertApproxEqRel(answer, expected, 1e11);
	}

	// ─── history ─────────────────────────────────────────────────────────────────

	function test_revertsWhileThePoolRemembersLessThanTheWindow() public {
		MockERC20 gme = _stock();
		ScriptedCLPool pool = _pool(gme);
		B20PoolPriceAdapter adapter = _adapter(pool, gme);

		pool.setHistory(10 minutes);
		assertEq(adapter.historySeconds(), 10 minutes);
		vm.expectRevert(abi.encodeWithSelector(B20PoolPriceAdapter.ShortHistory.selector, 10 minutes));
		adapter.latestRoundData();

		pool.setHistory(30 minutes - 1);
		vm.expectRevert(abi.encodeWithSelector(B20PoolPriceAdapter.ShortHistory.selector, 30 minutes - 1));
		adapter.latestRoundData();
	}

	function test_readsAtExactlyTheWindow() public {
		MockERC20 gme = _stock();
		ScriptedCLPool pool = _pool(gme);
		pool.setHistory(30 minutes);
		assertApproxEqRel(_answer(_adapter(pool, gme)), GME_PRICE, 1e9);
	}

	/// A ring that just grew: the slot after the newest is reserved but unwritten, so slot 0 holds the oldest.
	function test_findsTheOldestObservationInSlotZeroWhileTheRingGrows() public {
		MockERC20 gme = _stock();
		ScriptedCLPool pool = _pool(gme);
		B20PoolPriceAdapter adapter = _adapter(pool, gme);

		pool.setGrowingHistory(10 minutes);
		vm.expectRevert(abi.encodeWithSelector(B20PoolPriceAdapter.ShortHistory.selector, 10 minutes));
		adapter.latestRoundData();

		pool.setGrowingHistory(31 minutes);
		assertEq(adapter.historySeconds(), 31 minutes);
		assertApproxEqRel(_answer(adapter), GME_PRICE, 1e9);
	}

	// ─── the feed's shape ────────────────────────────────────────────────────────

	function test_answersAreStampedNowWithEighteenDecimals() public {
		MockERC20 gme = _stock();
		B20PoolPriceAdapter adapter = _adapter(_pool(gme), gme);
		(uint80 roundId,, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound) = adapter.latestRoundData();
		assertEq(adapter.decimals(), 18);
		assertEq(updatedAt, block.timestamp);
		assertEq(startedAt, block.timestamp);
		assertEq(roundId, uint80(block.timestamp));
		assertEq(answeredInRound, roundId);
		assertEq(adapter.description(), 'GMEc / USD (pool)');
	}

	function test_recordsWhatItPrices() public {
		MockERC20 gme = _stock();
		ScriptedCLPool pool = _pool(gme);
		B20PoolPriceAdapter adapter = _adapter(pool, gme);
		assertEq(adapter.pool(), address(pool));
		assertEq(adapter.token(), address(gme));
		assertEq(adapter.quoteAsset(), address(usdc));
		assertEq(adapter.tokenIsToken0(), pool.token0() == address(gme));
		assertEq(adapter.tokenDecimals(), 8);
		assertEq(adapter.quoteDecimals(), 6);
		assertEq(address(adapter.valueInterpreter()), address(vi));
	}

	/// 3,916.24 GMEc, what the pool held, through the ValueInterpreter in USDC.
	function test_valueInterpreterPricesAHoldingThroughTheAdapter() public {
		MockERC20 gme = _stock();
		B20PoolPriceAdapter adapter = _adapter(_pool(gme), gme);
		vm.prank(admin);
		vi.addPrimitive(address(gme), address(adapter), 1 hours);

		uint256 value = vi.calcCanonicalAssetValue(address(gme), 3_916.24e8, address(usdc));
		// 3,916.24 × $26.78216167 = $104,885.37
		assertApproxEqAbs(value, 104_885.37e6, 0.01e6);
	}

	function test_revertsWhenThePriceRoundsToNothing() public {
		MockERC20 gme = _stock();
		ScriptedCLPool pool = _pool(gme);
		pool.setOracle(_tickFor(pool, gme, -887_272), DUST);
		B20PoolPriceAdapter adapter = _adapter(pool, gme);
		vm.expectRevert(B20PoolPriceAdapter.NoPrice.selector);
		adapter.latestRoundData();
	}

	// ─── construction ────────────────────────────────────────────────────────────

	function test_refusesATokenThePoolDoesNotHold() public {
		MockERC20 gme = _stock();
		ScriptedCLPool pool = _pool(gme);
		MockERC20 other = _stock();
		vm.expectRevert(abi.encodeWithSelector(B20PoolPriceAdapter.TokenNotInPool.selector, address(other)));
		new B20PoolPriceAdapter(IValueInterpreter(address(vi)), address(pool), address(other), 8, '');
	}

	function test_refusesZeroArguments() public {
		MockERC20 gme = _stock();
		ScriptedCLPool pool = _pool(gme);
		vm.expectRevert(B20PoolPriceAdapter.ZeroArgument.selector);
		new B20PoolPriceAdapter(IValueInterpreter(address(0)), address(pool), address(gme), 8, '');
		vm.expectRevert(B20PoolPriceAdapter.ZeroArgument.selector);
		new B20PoolPriceAdapter(IValueInterpreter(address(vi)), address(0), address(gme), 8, '');
		vm.expectRevert(B20PoolPriceAdapter.ZeroArgument.selector);
		new B20PoolPriceAdapter(IValueInterpreter(address(vi)), address(pool), address(0), 8, '');
	}

	function test_refusesDecimalsThePriceMathCannotTake() public {
		MockERC20 gme = _stock();
		ScriptedCLPool pool = _pool(gme);
		vm.expectRevert(abi.encodeWithSelector(B20PoolPriceAdapter.UnsupportedDecimals.selector, uint8(39)));
		new B20PoolPriceAdapter(IValueInterpreter(address(vi)), address(pool), address(gme), 39, '');
	}

	/// The constructor takes the token's decimals as given: a B20 token is a precompile a local run can't call.
	function test_neverCallsTheToken() public {
		MockERC20 gme = _stock();
		ScriptedCLPool pool = _pool(gme);
		vm.etch(address(gme), hex'fe'); // any call to the token now reverts
		B20PoolPriceAdapter adapter = new B20PoolPriceAdapter(IValueInterpreter(address(vi)), address(pool), address(gme), 8, '');
		assertApproxEqRel(_answer(adapter), GME_PRICE, 1e9);
	}
}
