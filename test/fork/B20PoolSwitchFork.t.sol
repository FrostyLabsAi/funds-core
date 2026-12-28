// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {Test} from 'forge-std/Test.sol';
import {IERC20} from '@openzeppelin/contracts/token/ERC20/IERC20.sol';
import {ListNewAssets} from '../../script/listings/ListNewAssets.s.sol';
import {NewListings} from '../../script/listings/NewListings.sol';
import {Release} from '../../script/release/Release.sol';
import {B20LocalStandIns} from '../../script/release/B20LocalStandIn.sol';
import {IComptroller} from '../../src/interfaces/IComptroller.sol';
import {IValueInterpreterAdmin} from '../../src/interfaces/IValueInterpreterAdmin.sol';
import {AggregatorV3Interface} from '../../src/interfaces/AggregatorV3Interface.sol';
import {B20VerantaPriceAdapter} from '../../src/pricing/B20VerantaPriceAdapter.sol';
import {B20PoolPriceAdapter} from '../../src/pricing/B20PoolPriceAdapter.sol';
import {ValueInterpreter} from '../../src/core/ValueInterpreter.sol';
import {TickMath} from '../../src/libraries/TickMath.sol';
import {PoolPriceMath} from '../../src/libraries/PoolPriceMath.sol';

/// @dev What the test uses of a live fund, beyond IComptroller.
interface ILiveFund {
	function calcGav() external returns (uint256);
	function calcAssetGav(address asset) external returns (uint256);
	function requestDeposit(uint256 assets, uint256 maxSharePrice) external;
	function executeDepositRequest(address depositor) external;
	function minRequestDuration() external view returns (uint256);
	function sharesActionTimelock() external view returns (uint256);
	function redemptionQueue() external view returns (address);
}

interface ILiveQueue {
	function requestRedeem(address comptroller, uint256 shares) external returns (uint256 id);
	function settle(address comptroller, uint256 maxRequests) external returns (uint256 settled);
}

/// @notice The 2026-12-28 switches (deployments/listings-2026-12-28.json): 16 Coinbase stocks move off Veranta's price onto
///         their own pools', on the live release at a block during Veranta's outage. ListNewAssets' own steps run as the
///         registrar's owner. Coinbase stock tokens are stand-ins holding the real decimals and multiplier.
///         Run: BASE_MAINNET_RPC=<archive url> forge test --match-path test/fork/B20PoolSwitchFork.t.sol -vv
contract B20PoolSwitchForkTest is Test, ListNewAssets {
	/// @dev 2026-12-28, Veranta's price feed answering 500.
	uint256 internal constant FORK_BLOCK = 76_416_100;
	string internal constant LIST_PATH = 'deployments/listings-2026-12-28.json';
	address internal constant DEPLOYER = 0xaE51f2EfE70e57b994BE8F7f97C4dC824c51802a;
	address internal constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
	address internal constant MRNAC = 0xB200000000000000000000e215e9B76ecBA02468;
	address internal constant MRNAC_POOL = 0x4ae3780242F43ef63C471Fb8c2E9D30ec5fd5821;
	address internal constant MRNA_VAULT = 0xa6C75B875eE427A3013736d3a4D102e0871Fa16c;
	uint256 internal constant MRNA_PAIR = 128;
	/// @dev SNDKc, on its Chainlink feed, and held by the fund below.
	address internal constant SNDKC = 0xb200000000000000000000397293Cb8cda9a10c5;
	address internal constant AMDC_POOL = 0x138Cb591C4A7D854D796E1906af8228d84CB7642;
	/// @dev A live fund holding the USDC-MRNAc vault, whose value could not be read.
	address internal constant FUND = 0x4Ac6cE4355A02b0e6d0dF0315dd1D5658110c714;
	uint256 internal constant STOCKS = 16;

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
		B20LocalStandIns.standIn(_officialB20(list, '.b20PoolSwitches'));
		address[] memory held = new address[](1);
		held[0] = SNDKC;
		B20LocalStandIns.standIn(held);
	}

	/// @dev The script's steps as the owner sends them. External, so a test can expect its revert.
	function listAsOwner() external {
		vm.startPrank(DEPLOYER);
		_list(d, list);
		vm.stopPrank();
	}

	function switchAsOwner(address token, address pool, uint256 pairIndex) external {
		vm.startPrank(DEPLOYER);
		NewListings.b20PoolSwitch(d, token, pool, pairIndex, 'X');
		vm.stopPrank();
	}

	/// @dev Every pool's history reserved, as the helper's history step leaves it: written into slot0's answer, because a fork
	///      loads every grown slot from the RPC (B20PoolListingFork grows a real one). The 30 minutes are the pools' own.
	function _ready() internal {
		for (uint256 i; i < STOCKS; ++i) {
			_reserve(vm.parseJsonAddress(list, string.concat('.b20PoolSwitches[', vm.toString(i), '].pool')), 2000);
		}
	}

	function _reserve(address pool, uint16 slots) internal {
		(uint160 sqrtPriceX96, int24 tick, uint16 index, uint16 cardinality,, bool unlocked) = _slot0(pool);
		vm.mockCall(pool, abi.encodeWithSignature('slot0()'), abi.encode(sqrtPriceX96, tick, index, cardinality, slots, unlocked));
	}

	/// @dev `token`'s Chainlink answer, given now.
	function _refresh(address token) internal {
		address feed = _aggregator(token);
		(uint80 id, int256 answer,,,) = AggregatorV3Interface(feed).latestRoundData();
		vm.mockCall(
			feed, abi.encodeCall(AggregatorV3Interface.latestRoundData, ()), abi.encode(id, answer, block.timestamp, block.timestamp, id)
		);
	}

	function _slot0(address pool) internal view returns (uint160, int24, uint16, uint16, uint16, bool) {
		(bool ok, bytes memory data) = pool.staticcall(abi.encodeWithSignature('slot0()'));
		require(ok, 'slot0');
		return abi.decode(data, (uint160, int24, uint16, uint16, uint16, bool));
	}

	function _aggregator(address token) internal view returns (address aggregator) {
		(aggregator,,,) = d.valueInterpreter.getAssetInfo(token);
	}

	/// @dev USD (18 decimals) per whole stock at the pool's price right now; every pool here is USDC as token0, the stock as token1.
	function _spot(address pool) internal view returns (uint256) {
		(, int24 tick,,,,) = _slot0(pool);
		return PoolPriceMath.usdPerAssetAtSqrtP(TickMath.getSqrtRatioAtTick(tick), false, 8, 6, d.valueInterpreter.calcUsdRate(USDC));
	}

	function test_everyStock_isUnreadableBefore_andAtItsPoolAfter() public {
		if (!forked) return;
		_ready();
		assertFalse(vm.keyExistsJson(list, string.concat('.b20PoolSwitches[', vm.toString(STOCKS), ']')), 'the list holds exactly these');
		address[] memory tokens = _tokens(list, '.b20PoolSwitches');
		for (uint256 i; i < STOCKS; ++i) {
			// a price that expired, or one nobody has stored yet
			(bool ok, bytes memory err) = address(d.valueInterpreter).staticcall(abi.encodeCall(ValueInterpreter.calcUsdRate, (tokens[i])));
			assertFalse(ok, 'unreadable before');
			assertTrue(bytes4(err) == B20VerantaPriceAdapter.StalePush.selector || bytes4(err) == B20VerantaPriceAdapter.NeverPushed.selector);
		}

		this.listAsOwner();
		for (uint256 i; i < STOCKS; ++i) {
			string memory at = string.concat('.b20PoolSwitches[', vm.toString(i), ']');
			string memory symbol = vm.parseJsonString(list, string.concat(at, '.symbol'));
			address pool = vm.parseJsonAddress(list, string.concat(at, '.pool'));
			(address aggregator, uint32 heartbeat, uint8 assetDecimals, uint8 rateDecimals) = d.valueInterpreter.getAssetInfo(tokens[i]);
			assertEq(B20PoolPriceAdapter(aggregator).pool(), pool, symbol);
			assertEq(B20PoolPriceAdapter(aggregator).token(), tokens[i], symbol);
			assertEq(heartbeat, 1 hours, symbol);
			assertEq(assetDecimals, 8, symbol);
			assertEq(rateDecimals, 18, symbol);
			assertEq(d.registrar.poolPricedAdapter(tokens[i]), address(0), 'not a long-tail token');

			uint256 rate = d.valueInterpreter.calcUsdRate(tokens[i]);
			emit log_named_decimal_uint(symbol, rate, 18);
			assertApproxEqRel(rate, _spot(pool), 0.02e18, symbol);
			(int256 min, int256 max) = d.valueInterpreter.answerBounds(tokens[i]);
			assertEq(min, int256(rate) / 3, symbol);
			assertEq(max, int256(rate) * 3, symbol);
		}
	}

	/// @dev Moderna traded at $230.8 to $232.4 on Veranta's own stream around this block: a figure from outside the pool.
	function test_moderna_isAtTheMarket() public {
		if (!forked) return;
		_ready();
		this.listAsOwner();
		assertApproxEqRel(d.valueInterpreter.calcUsdRate(MRNAC), 231.6e18, 0.02e18);
	}

	function test_aStockWaitsOnVerantasPrice_untilItsHistoryIsReserved() public {
		if (!forked) return;
		_ready();
		_reserve(MRNAC_POOL, 1999);
		address before = _aggregator(MRNAC);
		this.listAsOwner();
		assertEq(_aggregator(MRNAC), before, 'still on Veranta');
		assertEq(B20PoolPriceAdapter(_aggregator(_tokens(list, '.b20PoolSwitches')[0])).token(), _tokens(list, '.b20PoolSwitches')[0], 'the rest moved');

		_reserve(MRNAC_POOL, 2000);
		this.listAsOwner();
		assertEq(B20PoolPriceAdapter(_aggregator(MRNAC)).pool(), MRNAC_POOL, 'moved once it is');
	}

	function test_aSecondRunChangesNothing() public {
		if (!forked) return;
		_ready();
		this.listAsOwner();
		address aggregator = _aggregator(MRNAC);
		(int256 min, int256 max) = d.valueInterpreter.answerBounds(MRNAC);

		// the price moved 20% since: the band stays where the switch put it
		(, int256 answer,,,) = AggregatorV3Interface(aggregator).latestRoundData();
		vm.mockCall(
			aggregator,
			abi.encodeCall(AggregatorV3Interface.latestRoundData, ()),
			abi.encode(uint80(1), answer * 12 / 10, block.timestamp, block.timestamp, uint80(1))
		);
		this.listAsOwner();
		assertEq(_aggregator(MRNAC), aggregator, 'the same adapter');
		(int256 minAfter, int256 maxAfter) = d.valueInterpreter.answerBounds(MRNAC);
		assertEq(minAfter, min);
		assertEq(maxAfter, max);
	}

	/// @dev The feed's transaction landed and the band's didn't: the price is refused, and the next run finishes the job.
	function test_aRunStoppedBeforeTheBand_isFinishedByTheNext() public {
		if (!forked) return;
		_ready();
		vm.startPrank(DEPLOYER);
		B20PoolPriceAdapter adapter = new B20PoolPriceAdapter(d.clmFeed.valueInterpreter(), MRNAC_POOL, MRNAC, 8, 'MRNAc / USD (pool)');
		d.registrar.execute(abi.encodeCall(IValueInterpreterAdmin.addPrimitive, (MRNAC, address(adapter), 1 hours)));
		vm.stopPrank();
		vm.expectPartialRevert(ValueInterpreter.AnswerOutOfBounds.selector);
		d.valueInterpreter.calcUsdRate(MRNAC);

		this.listAsOwner();
		assertEq(_aggregator(MRNAC), address(adapter), 'the adapter that landed');
		assertApproxEqRel(d.valueInterpreter.calcUsdRate(MRNAC), _spot(MRNAC_POOL), 0.02e18);
	}

	function test_onlyItsOwnVerantaPriceIsReplaced() public {
		if (!forked) return;
		_ready();
		address sndkFeed = _aggregator(SNDKC);
		vm.expectRevert(abi.encodeWithSelector(NewListings.PricedAnotherWay.selector, SNDKC, sndkFeed));
		this.switchAsOwner(SNDKC, MRNAC_POOL, MRNA_PAIR);

		address mrna = _aggregator(MRNAC);
		vm.expectRevert(abi.encodeWithSelector(NewListings.PricedAnotherWay.selector, MRNAC, mrna));
		this.switchAsOwner(MRNAC, MRNAC_POOL, MRNA_PAIR + 1);

		vm.expectRevert(abi.encodeWithSelector(B20PoolPriceAdapter.TokenNotInPool.selector, MRNAC));
		this.switchAsOwner(MRNAC, AMDC_POOL, MRNA_PAIR);
	}

	/// @dev The report behind this: the fund's Moderna vault read as nothing, and no deposit or exit could settle.
	function test_theFundThatCouldNotBeValued_takesADepositAndPaysAnExit() public {
		if (!forked) return;
		_ready();
		ILiveFund fund = ILiveFund(FUND);
		vm.expectPartialRevert(B20VerantaPriceAdapter.StalePush.selector);
		fund.calcGav();

		this.listAsOwner();
		uint256 vaultValue = fund.calcAssetGav(MRNA_VAULT);
		uint256 gas = gasleft();
		uint256 gav = fund.calcGav();
		emit log_named_uint('gas, the fund\'s value', gas - gasleft());
		emit log_named_decimal_uint('the fund\'s Moderna vault, USDC', vaultValue, 6);
		emit log_named_decimal_uint('the fund, USDC', gav, 6);
		// 3.84 USDC and 0.9665 MRNAc in it at $231.6 is $227.7
		assertApproxEqRel(vaultValue, 227.7e6, 0.03e18);
		assertGt(gav, vaultValue);

		address investor = makeAddr('investor');
		deal(USDC, investor, 100e6);
		vm.startPrank(investor);
		IERC20(USDC).approve(FUND, 100e6);
		fund.requestDeposit(100e6, type(uint256).max);
		vm.stopPrank();
		vm.warp(block.timestamp + fund.minRequestDuration() + 1);
		vm.prank(investor);
		fund.executeDepositRequest(investor);
		IERC20 shares = IERC20(address(IComptroller(FUND).shares()));
		uint256 bought = shares.balanceOf(investor);
		assertGt(bought, 0, 'shares for the deposit');

		vm.warp(block.timestamp + fund.sharesActionTimelock() + 1);
		ILiveQueue queue = ILiveQueue(fund.redemptionQueue());
		vm.startPrank(investor);
		shares.approve(address(queue), bought);
		queue.requestRedeem(FUND, bought);
		vm.stopPrank();
		// a day on, the two Chainlink feeds this fund reads stand still on a fork: USDC's is past its heartbeat, and SNDKc's (the
		// other vault) reads as a closed market, which exits wait for. Their times alone are moved up, as the live feeds' would be:
		// were Moderna's price holding the exit too, it still would
		_refresh(USDC);
		_refresh(SNDKC);
		vm.prank(IComptroller(FUND).fundOwner());
		assertEq(queue.settle(FUND, 1), 1, 'settled');
		assertEq(shares.balanceOf(investor), 0);
		assertApproxEqRel(IERC20(USDC).balanceOf(investor), 100e6, 0.02e18, 'paid back what went in');
	}
}
