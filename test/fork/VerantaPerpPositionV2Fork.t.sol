// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IERC20} from '@openzeppelin/contracts/token/ERC20/IERC20.sol';
import {Comptroller} from '../../src/core/Comptroller.sol';
import {IExternalPosition} from '../../src/interfaces/IExternalPosition.sol';
import {IVerantaTradingRouter, IVerantaMulticall, IVerantaTradingStorage} from '../../src/interfaces/external/IVeranta.sol';
import {VerantaPerpPosition} from '../../src/positions/VerantaPerpPosition.sol';
import {VerantaPerpPositionV2} from '../../src/positions/VerantaPerpPositionV2.sol';
import {VerantaPerpPositionV2Factory} from '../../src/positions/VerantaPerpPositionV2Factory.sol';
import {BaseMainnet} from '../../script/release/BaseMainnet.sol';
import {PerpAccountV2} from '../../script/perp-v2/PerpAccountV2.sol';
import {ReleaseFork} from './utils/ReleaseFork.sol';
import {IVerantaOperatorRouter} from './utils/IVerantaOperatorRouter.sol';

/// @dev Veranta's own record of a trader's delegation (TradingRouter.multipleDelegations).
interface IVerantaDelegations {
	function multipleDelegations(address trader, address delegate) external view returns (bool isEnabled, uint256 expiry);
	function delegatedAction(address trader, bytes calldata call_data) external payable;
}

/// @notice VerantaPerpPositionV2 against the LIVE Veranta contracts on a Base fork (spec
///         docs/superpowers/specs/2026-12-14-perp-account-v2-design.md §6): the keeper trades through the account, Veranta
///         holds no delegation for it, and valuation reads the account's list with Automation on. At
///         VerantaPerpPositionFork's pinned block, with its real ETH Lazer packet (Veranta operator tx 0xd18f6433…ba60, ETH
///         $2,685.28631153, published 1790818690). Veranta's operator doesn't run on a fork, so market orders are filled
///         here the way it fills them.
///         Run: BASE_MAINNET_RPC=<archive url> forge test --match-path test/fork/VerantaPerpPositionV2Fork.t.sol -vv -j 1
contract VerantaPerpPositionV2ForkTest is ReleaseFork {
	uint256 internal constant PINNED_BLOCK = 52014634;

	address internal constant ROUTER = BaseMainnet.VERANTA_ROUTER;
	address internal constant TRADING_STORAGE = BaseMainnet.VERANTA_STORAGE;
	address internal constant MULTICALL = BaseMainnet.VERANTA_MULTICALL;
	address internal constant PAIR_STORAGE = BaseMainnet.VERANTA_PAIR_STORAGE;
	uint256 internal constant V2_TYPE = BaseMainnet.VERANTA_PERP_V2_TYPE;
	uint256 internal constant ETH_PAIR = 0;

	address internal constant VERANTA_OPERATOR = 0xe8f6E3281AAa99404003ecA9fb0653d751D4BC92;
	bytes internal constant ETH_LAZER_PACKET =
		hex'2a22999a8d1af8074fe03346a450526acd9efd7255fdd0011ee5b81b35ee7e141394ff1d3ce318786081e862d3f15b5a6cb91e23d116612faecbcd50c0e406ae77f05fae01003293c7d37500065cbd77e90c4003010000000204000000003e858dbd7104fff805000000000924390f0c0100065cbd77e90c40';
	uint256 internal constant ETH_PACKET_TS = 1790818690;
	uint256 internal constant ETH_PACKET_PRICE = 26_852_863_115_300;
	uint8 internal constant PYTH_LAZER = 1;

	VerantaPerpPositionV2Factory internal v2Factory;

	function _forkBlock() internal pure override returns (uint256) {
		return PINNED_BLOCK;
	}

	function setUp() public override {
		super.setUp();
		if (!forked) return;
		_copyPairAsset(ETH_PAIR);
		// the rollout step itself (script/perp-v2/DeployPerpAccountV2.s.sol): a V2 factory over the SAME perp config, under
		// its own type. Type 6 is left as it is
		v2Factory = PerpAccountV2.deploy(r);
	}

	/// The rollout step: type 8 is the V2 factory over the release's own perp config, type 6 is untouched, and a second run
	/// is refused instead of overwriting the type.
	function test_fork_deployRegistersType8_leavesType6_andRefusesASecondRun() public {
		vm.skip(!forked);
		assertEq(V2_TYPE, 8);
		assertEq(r.factory.positionTypeFactories(V2_TYPE), address(v2Factory));
		assertEq(address(v2Factory.config()), address(r.perpConfig));
		assertEq(r.factory.positionTypeFactories(BaseMainnet.VERANTA_PERP_TYPE), address(r.perpFactory));
		vm.expectRevert(abi.encodeWithSelector(PerpAccountV2.TypeTaken.selector, V2_TYPE, address(v2Factory)));
		this.deployAgain();
	}

	function deployAgain() external {
		PerpAccountV2.deploy(r);
	}

	/// The whole point: with Automation on the keeper opens through the account, Veranta holds no delegation for it, the
	/// pair is listed before the fill, and the filled short is valued from the list.
	function test_fork_keeperOpensThroughTheAccount_listedAndValued() public {
		vm.skip(!forked);
		(, address p) = _accountWithAutomation(100e6);
		assertEq(address(VerantaPerpPositionV2(payable(p)).perpConfig()), address(r.perpConfig), 'the fund knows it as a perp account');

		(bool delegated,) = IVerantaDelegations(ROUTER).multipleDelegations(p, keeper);
		assertFalse(delegated, 'Veranta holds no delegation for the account');
		vm.prank(keeper);
		(bool ok,) = ROUTER.call(abi.encodeCall(IVerantaDelegations.delegatedAction, (p, _routerOpen(p, 100e6))));
		assertFalse(ok, 'Veranta refuses the keeper outside the account');

		vm.prank(keeper);
		VerantaPerpPositionV2(payable(p)).receiveCallFromKeeper(_open(100e6, false));
		uint256[] memory held = VerantaPerpPositionV2(payable(p)).heldPairs();
		assertEq(held.length, 1, 'listed before the fill');
		assertEq(held[0], ETH_PAIR);
		assertEq(_valueAt(p, ETH_PACKET_PRICE), 100e6, 'the pending order at its collateral');

		_toPacketTime();
		_fill(p);
		int256 value = _valueAt(p, ETH_PACKET_PRICE);
		assertGt(value, 99e6, 'the filled short is valued from the list');
		assertLe(value, 100e6);
	}

	/// The keeper's close pays back to the account, and nowhere else.
	function test_fork_keeperClosesThroughTheAccount() public {
		vm.skip(!forked);
		(, address p) = _accountWithAutomation(100e6);
		vm.prank(keeper);
		VerantaPerpPositionV2(payable(p)).receiveCallFromKeeper(_open(100e6, false));
		_toPacketTime();
		_fill(p);
		uint256 collateral = IVerantaTradingStorage(TRADING_STORAGE).openTrades(p, ETH_PAIR, 0).initialPosToken;

		vm.prank(keeper);
		VerantaPerpPositionV2(payable(p)).receiveCallFromKeeper(
			abi.encode(uint8(VerantaPerpPositionV2.Action.CloseTrade), abi.encode(ETH_PAIR, uint256(0), collateral, ETH_PACKET_PRICE))
		);
		_execute(p);
		assertEq(IVerantaTradingStorage(TRADING_STORAGE).openTradesCount(p, ETH_PAIR), 0, 'fully closed');
		uint256 back = IERC20(USDC).balanceOf(p);
		assertGt(back, 99e6, 'the close paid the account');
		assertEq(_valueAt(p, ETH_PACKET_PRICE), int256(back));
	}

	/// The keeper's AddMargin with Veranta's real signed packet: the 1 wei verification fee is the keeper's own.
	function test_fork_keeperAddsMarginWithTheRealPacket() public {
		vm.skip(!forked);
		(, address p) = _accountWithAutomation(150e6);
		vm.prank(keeper);
		VerantaPerpPositionV2(payable(p)).receiveCallFromKeeper(_open(100e6, false));
		_toPacketTime();
		_fill(p);
		uint256 collateral0 = IVerantaTradingStorage(TRADING_STORAGE).openTrades(p, ETH_PAIR, 0).initialPosToken;

		vm.warp(ETH_PACKET_TS + 29);
		vm.deal(keeper, 1);
		vm.prank(keeper);
		VerantaPerpPositionV2(payable(p)).receiveCallFromKeeper{value: 1}(
			abi.encode(uint8(VerantaPerpPositionV2.Action.AddMargin), abi.encode(ETH_PAIR, uint256(0), uint256(50e6), _packet(), PYTH_LAZER, uint256(1)))
		);
		assertEq(IVerantaTradingStorage(TRADING_STORAGE).openTrades(p, ETH_PAIR, 0).initialPosToken, collateral0 + 50e6);
		assertEq(IERC20(USDC).balanceOf(p), 0, 'from the account\'s own USDC');
		assertEq(keeper.balance, 0, 'the keeper paid the 1 wei fee');
	}

	/// What the walk cost: one valuation of an account holding one trade with Automation on, the live account against V2,
	/// each cooled (closer to a real transaction) and warm.
	function test_fork_automationOn_valuationGas_liveAccountVsV2() public {
		vm.skip(!forked);
		// two funds, each with an account and Automation on. Setting up a fund moves the clock, the real packet is tied to its
		// own second, and Veranta expires a pending order after a number of blocks: so the clock is set to 20 s before the
		// packet when the keeper opens
		Comptroller liveFund = _fundWithDeposit(10_000e6);
		vm.prank(manager);
		address live = liveFund.createExternalPosition(BaseMainnet.VERANTA_PERP_TYPE, '');
		_actFunded(liveFund, live, 100e6, abi.encode(uint8(VerantaPerpPosition.Action.SetAutopilot), abi.encode(block.timestamp + 30 days)));
		(, address p) = _accountWithAutomation(100e6);
		vm.warp(ETH_PACKET_TS - 20);

		// the live account: the keeper trades through Veranta's delegation, so valuation walks every Veranta pair
		vm.prank(keeper);
		(bool ok,) = ROUTER.call(abi.encodeCall(IVerantaDelegations.delegatedAction, (live, _routerOpen(live, 100e6))));
		assertTrue(ok, 'the keeper opened on the live account through its delegation');
		vm.prank(keeper);
		VerantaPerpPositionV2(payable(p)).receiveCallFromKeeper(_open(100e6, false));
		_toPacketTime();
		_fill(live);
		_fill(p);

		uint256 liveCooled = _cooledValuationGas(live);
		_valuationGas(live);
		uint256 liveWarm = _valuationGas(live);
		uint256 v2Cooled = _cooledValuationGas(p);
		_valuationGas(p);
		uint256 v2Warm = _valuationGas(p);
		emit log_named_uint('pairs on Veranta at this block', IVerantaPairCount(PAIR_STORAGE).pairsCount());
		emit log_named_uint('getManagedAssets gas, live account, Automation on, cooled', liveCooled);
		emit log_named_uint('getManagedAssets gas, live account, Automation on, warm', liveWarm);
		emit log_named_uint('getManagedAssets gas, V2, Automation on, cooled', v2Cooled);
		emit log_named_uint('getManagedAssets gas, V2, Automation on, warm', v2Warm);
		assertEq(_valueAt(p, ETH_PACKET_PRICE), _valueAt(live, ETH_PACKET_PRICE), 'the same trade, the same value');
		assertLt(v2Cooled * 5, liveCooled, 'V2 costs under a fifth of the walk');
		assertLt(v2Warm * 5, liveWarm);
	}

	// ─── helpers ─────────────────────────────────────────────────────────────────

	/// @dev A fresh fund on the release with a V2 account holding `usdc`, Automation on for 30 days.
	function _accountWithAutomation(uint256 usdc) internal returns (Comptroller fund, address p) {
		fund = _fundWithDeposit(10_000e6);
		vm.prank(manager);
		p = fund.createExternalPosition(V2_TYPE, '');
		_actFunded(fund, p, usdc, abi.encode(uint8(VerantaPerpPositionV2.Action.SetAutopilot), abi.encode(block.timestamp + 30 days)));
		assertEq(VerantaPerpPositionV2(payable(p)).activeDelegate(), keeper);
	}

	function _actFunded(Comptroller fund, address p, uint256 usdc, bytes memory data) internal {
		address[] memory assets = new address[](1);
		assets[0] = USDC;
		uint256[] memory amounts = new uint256[](1);
		amounts[0] = usdc;
		vm.prank(manager);
		fund.callOnExternalPosition(p, assets, amounts, new address[](0), data);
	}

	/// @dev A 5× ETH market order of `collateral` at the packet's price, in the account's own encoding.
	function _open(uint256 collateral, bool buy) internal pure returns (bytes memory) {
		return abi.encode(
			uint8(VerantaPerpPositionV2.Action.OpenTrade),
			abi.encode(ETH_PAIR, collateral, uint256(5e10), buy, ETH_PACKET_PRICE, uint256(1e10), uint8(0), uint256(0), uint256(0))
		);
	}

	/// @dev The same short as a direct call to Veranta's router, which only a delegate can make for `trader`.
	function _routerOpen(address trader, uint256 collateral) internal pure returns (bytes memory) {
		return abi.encodeCall(
			IVerantaTradingRouter.openTrade,
			(
				IVerantaTradingRouter.Trade({
					trader: trader, pairIndex: ETH_PAIR, index: 0, initialPosToken: 0, positionSizeUSDC: collateral,
					openPrice: ETH_PACKET_PRICE, buy: false, leverage: 5e10, tp: 0, sl: 0, timestamp: 0
				}),
				0,
				1e10
			)
		);
	}

	function _toPacketTime() internal {
		vm.roll(block.number + (ETH_PACKET_TS + 2 - block.timestamp) / 2);
		vm.warp(ETH_PACKET_TS + 2);
	}

	/// @dev Fill the account's one pending market open the way Veranta's operator does.
	function _fill(address position) internal {
		_execute(position);
		assertEq(IVerantaTradingStorage(TRADING_STORAGE).openTradesCount(position, ETH_PAIR), 1, 'a stored trade');
	}

	/// @dev Execute the account's one pending market order (an open or a close) as Veranta's operator.
	function _execute(address position) internal {
		IVerantaMulticall.PendingOrder[] memory pending = IVerantaMulticall(MULTICALL).getPendingOrder(position);
		assertEq(pending.length, 1);
		vm.deal(VERANTA_OPERATOR, 1 ether);
		vm.prank(VERANTA_OPERATOR);
		IVerantaOperatorRouter(ROUTER).executeMarketOrder{value: 1}(pending[0].orderId, _packet(), PYTH_LAZER, _spread());
		assertEq(IVerantaMulticall(MULTICALL).getPendingOrder(position).length, 0, 'executed');
	}

	function _packet() internal pure returns (bytes[] memory update) {
		update = new bytes[](1);
		update[0] = ETH_LAZER_PACKET;
	}

	/// @dev The spread params of Veranta's real open tx (0xd18f6433…ba60).
	function _spread() internal pure returns (IVerantaOperatorRouter.OffChainSpreadParams memory) {
		return IVerantaOperatorRouter.OffChainSpreadParams({
			spreadP: 1e8, bookDepth: 0, impactParam: 0, byPass: true, maxSpreadP: 0, slot1: false, slot3: 0
		});
	}

	function _cooledValuationGas(address p) internal returns (uint256) {
		vm.cool(p);
		vm.cool(TRADING_STORAGE);
		vm.cool(MULTICALL);
		vm.cool(PAIR_STORAGE);
		vm.cool(address(r.perpConfig));
		vm.cool(USDC);
		vm.cool(WETH);
		return _valuationGas(p);
	}

	function _valuationGas(address p) internal returns (uint256 used) {
		uint256 before = gasleft();
		IExternalPosition(p).getManagedAssets();
		used = before - gasleft();
	}

	/// @dev The account as NAV counts it, with its WETH leg at `price` (1e10) instead of the VI's.
	function _valueAt(address position, uint256 price) internal returns (int256 value) {
		(address[] memory m, uint256[] memory ma) = IExternalPosition(position).getManagedAssets();
		(address[] memory d, uint256[] memory da) = IExternalPosition(position).getDebtAssets();
		for (uint256 i; i < m.length; ++i) {
			if (m[i] == USDC) value += int256(ma[i]);
			else if (m[i] == WETH) value += int256(ma[i] * price / 1e10 / 1e12);
		}
		for (uint256 i; i < d.length; ++i) {
			if (d[i] == USDC) value -= int256(da[i]);
			else if (d[i] == WETH) value -= int256(da[i] * price / 1e10 / 1e12);
		}
	}
}

interface IVerantaPairCount {
	function pairsCount() external view returns (uint256);
}
