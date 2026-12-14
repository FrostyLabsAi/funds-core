// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {FundHost} from './utils/FundHost.sol';
import {Test} from 'forge-std/Test.sol';
import {IERC20} from '@openzeppelin/contracts/token/ERC20/IERC20.sol';
import {FundFactory} from '../src/core/FundFactory.sol';
import {SharesVaultDeployer} from '../src/core/SharesVaultDeployer.sol';
import {Comptroller} from '../src/core/Comptroller.sol';
import {ValueInterpreter} from '../src/core/ValueInterpreter.sol';
import {VerantaPerpConfig} from '../src/positions/VerantaPerpConfig.sol';
import {VerantaPerpPositionV2} from '../src/positions/VerantaPerpPositionV2.sol';
import {VerantaPerpPositionV2Factory} from '../src/positions/VerantaPerpPositionV2Factory.sol';
import {
	IVerantaTradingRouter,
	IVerantaMulticall,
	IVerantaPairStorage,
	IVerantaReferral
} from '../src/interfaces/external/IVeranta.sol';
import {MockERC20, MockAggregator} from './utils/Mocks.sol';
import {MockVeranta} from './utils/MockVeranta.sol';

/// @notice VerantaPerpPositionV2 (spec docs/superpowers/specs/2026-12-14-perp-account-v2-design.md): the keeper acts
///         through the account, so valuation reads the held-pairs list alone, Automation on or off. With it: valuation,
///         custody and referral, the unmapped-pair revert, the refused zero-fee order type, close costs and AddMargin.
contract VerantaPerpPositionV2Test is Test {
	uint256 internal constant VERANTA_TYPE_ID = 6;
	uint256 internal constant ETH_PAIR = 1;
	uint256 internal constant OTHER_PAIR = 3;

	FundFactory internal factory;
	ValueInterpreter internal interpreter;
	Comptroller internal comptroller;
	MockERC20 internal usdc;
	MockERC20 internal teth; // $2,500 feed price
	MockAggregator internal tethFeed;
	MockVeranta internal veranta;
	VerantaPerpConfig internal perpConfig;
	VerantaPerpPositionV2Factory internal accountFactory;

	address internal admin = makeAddr('admin');
	address internal manager = makeAddr('manager');
	address internal alice = makeAddr('alice');
	address internal keeper = makeAddr('autopilotKeeper');

	function setUp() public {
		vm.warp(30 days);
		interpreter = new ValueInterpreter(admin);
		usdc = new MockERC20('USD Coin', 'USDC', 6);
		teth = new MockERC20('Test ETH', 'tETH', 18);
		tethFeed = new MockAggregator(8, 2_500e8);
		vm.startPrank(admin);
		interpreter.addPrimitive(address(usdc), address(new MockAggregator(8, 1e8)), 7 days);
		interpreter.addPrimitive(address(teth), address(tethFeed), 7 days);
		vm.stopPrank();

		veranta = new MockVeranta(IERC20(address(usdc)));
		perpConfig = new VerantaPerpConfig(
			IERC20(address(usdc)),
			IVerantaTradingRouter(address(veranta)),
			IVerantaMulticall(address(veranta)),
			address(veranta), // the mock is also the USDC spender (TradingStorage stand-in)
			IVerantaPairStorage(address(veranta)),
			keeper
		);
		perpConfig.setPairAsset(ETH_PAIR, address(teth));
		accountFactory = new VerantaPerpPositionV2Factory(perpConfig);

		factory = new FundFactory(interpreter, FundHost.deployer(), new SharesVaultDeployer());
		factory.registerPositionType(VERANTA_TYPE_ID, address(accountFactory));

		comptroller = Comptroller(
			factory.createFund(
				FundFactory.FundConfig({
					name: 'Veranta Hedge Fund',
					symbol: 'frVH',
					denominationAsset: IERC20(address(usdc)),
					fundOwner: manager,
					mgmtScaledPerSecondRate: 0,
					perfFeeBps: 0,
					sharesActionTimelock: 0,
					minRequestDuration: 30 minutes,
					executionWindow: 1 days,
					allowRiskyAssets: false
				})
			)
		);

		usdc.mint(alice, 10_000e6);
		vm.startPrank(alice);
		usdc.approve(address(comptroller), 10_000e6);
		comptroller.requestDeposit(10_000e6, type(uint256).max);
		vm.stopPrank();
		skip(30 minutes);
		comptroller.executeDepositRequest(alice);
	}

	// ─── helpers ────────────────────────────────────────────────────────────────

	function _createPosition() internal returns (VerantaPerpPositionV2 position) {
		vm.prank(manager);
		position = VerantaPerpPositionV2(payable(comptroller.createExternalPosition(VERANTA_TYPE_ID, '')));
	}

	function _none() internal pure returns (address[] memory a, uint256[] memory b) {
		a = new address[](0);
		b = new uint256[](0);
	}

	function _usdc(uint256 amount) internal view returns (address[] memory assets, uint256[] memory amounts) {
		assets = new address[](1);
		assets[0] = address(usdc);
		amounts = new uint256[](1);
		amounts[0] = amount;
	}

	function _call(VerantaPerpPositionV2 position, bytes memory actionData) internal {
		(address[] memory noAssets, uint256[] memory noAmounts) = _none();
		vm.prank(manager);
		comptroller.callOnExternalPosition(address(position), noAssets, noAmounts, noAssets, actionData);
	}

	/// @dev Move `amount` USDC vault → position along with `actionData`.
	function _callFunded(VerantaPerpPositionV2 position, uint256 amount, bytes memory actionData) internal {
		(address[] memory assets, uint256[] memory amounts) = _usdc(amount);
		(address[] memory noAssets,) = _none();
		vm.prank(manager);
		comptroller.callOnExternalPosition(address(position), assets, amounts, noAssets, actionData);
	}

	function _open(uint256 pairIndex, bool buy, uint8 orderType) internal pure returns (bytes memory) {
		return abi.encode(
			uint8(VerantaPerpPositionV2.Action.OpenTrade),
			abi.encode(pairIndex, uint256(1_000e6), uint256(2e10), buy, uint256(2_500e10), uint256(1e10), orderType, uint256(0), uint256(0))
		);
	}

	/// @dev Move 1,000 USDC vault → position and open: pair ETH, 2x, `buy`, ref price $2,500.
	function _openStandardTrade(VerantaPerpPositionV2 position, bool buy) internal {
		_callFunded(position, 1_000e6, _open(ETH_PAIR, buy, 0));
	}

	function _setAutopilot(VerantaPerpPositionV2 position) internal {
		_call(position, abi.encode(uint8(VerantaPerpPositionV2.Action.SetAutopilot), abi.encode(block.timestamp + 30 days)));
	}

	/// @dev The keeper's path: Automation on with 1,000 USDC parked at the account, then the keeper opens a 2× trade on
	///      `pairIndex` through the account itself.
	function _keeperOpen(VerantaPerpPositionV2 position, uint256 pairIndex, bool buy) internal {
		_callFunded(position, 1_000e6, abi.encode(uint8(VerantaPerpPositionV2.Action.SetAutopilot), abi.encode(block.timestamp + 90 days)));
		vm.prank(keeper);
		position.receiveCallFromKeeper(_open(pairIndex, buy, 0));
	}

	function _close(uint256 amount) internal pure returns (bytes memory) {
		return abi.encode(uint8(VerantaPerpPositionV2.Action.CloseTrade), abi.encode(ETH_PAIR, uint256(0), amount, uint256(2_500e10)));
	}

	function _margin(uint256 amount, uint256 fee) internal pure returns (bytes memory) {
		bytes[] memory packets = new bytes[](1);
		packets[0] = hex'beef';
		return abi.encode(uint8(VerantaPerpPositionV2.Action.AddMargin), abi.encode(ETH_PAIR, uint256(0), amount, packets, uint8(1), fee));
	}

	function _closeAll(VerantaPerpPositionV2 position) internal {
		_call(
			position,
			abi.encode(uint8(VerantaPerpPositionV2.Action.CloseTrade), abi.encode(ETH_PAIR, uint256(0), uint256(1_000e6), uint256(2_500e10)))
		);
	}

	// ─── open + pending state (ported) ──────────────────────────────────────────

	function test_openTrade_pendingOrderValuedAtCollateral() public {
		VerantaPerpPositionV2 position = _createPosition();
		assertEq(comptroller.calcGav(), 10_000e6);
		_openStandardTrade(position, false);
		assertEq(usdc.balanceOf(address(position)), 0);
		assertEq(usdc.balanceOf(address(veranta)), 1_000e6);
		assertEq(comptroller.calcGav(), 10_000e6);
	}

	function test_cancelPendingMarketOrder_refundsPosition() public {
		VerantaPerpPositionV2 position = _createPosition();
		_openStandardTrade(position, false);
		_call(position, abi.encode(uint8(VerantaPerpPositionV2.Action.CancelPendingMarketOrder), abi.encode(uint256(1))));
		assertEq(usdc.balanceOf(address(position)), 1_000e6);
		assertEq(comptroller.calcGav(), 10_000e6);
	}

	function test_openTrade_rejectsUnmappedPair() public {
		VerantaPerpPositionV2 position = _createPosition();
		(address[] memory assets, uint256[] memory amounts) = _usdc(1_000e6);
		(address[] memory noAssets,) = _none();
		vm.prank(manager);
		vm.expectRevert(abi.encodeWithSelector(VerantaPerpPositionV2.PairNotConfigured.selector, 99));
		comptroller.callOnExternalPosition(address(position), assets, amounts, noAssets, _open(99, false, 0));
	}

	function test_openTrade_rejectsUnsupportedUnderlying() public {
		MockERC20 rogue = new MockERC20('Rogue', 'RGE', 18);
		perpConfig.setPairAsset(7, address(rogue)); // mapped but not VI-priceable
		VerantaPerpPositionV2 position = _createPosition();
		(address[] memory assets, uint256[] memory amounts) = _usdc(1_000e6);
		(address[] memory noAssets,) = _none();
		vm.prank(manager);
		vm.expectRevert(abi.encodeWithSelector(VerantaPerpPositionV2.UnsupportedAsset.selector, address(rogue)));
		comptroller.callOnExternalPosition(address(position), assets, amounts, noAssets, _open(7, false, 0));
	}

	/// spec 2026-10-08 §3.4: Veranta's zero-fee "PnL" trades pay a profit share valuation doesn't model
	function test_openTrade_refusesTheZeroFeePnlOrderType() public {
		VerantaPerpPositionV2 position = _createPosition();
		(address[] memory assets, uint256[] memory amounts) = _usdc(1_000e6);
		(address[] memory noAssets,) = _none();
		vm.prank(manager);
		vm.expectRevert(abi.encodeWithSelector(VerantaPerpPositionV2.UnsupportedOrderType.selector, uint8(3)));
		comptroller.callOnExternalPosition(address(position), assets, amounts, noAssets, _open(ETH_PAIR, false, 3));
	}

	function test_openTrade_acceptsMarketStopAndLimitTypes() public {
		VerantaPerpPositionV2 position = _createPosition();
		for (uint8 orderType; orderType <= 2; ++orderType) {
			_callFunded(position, 1_000e6, _open(ETH_PAIR, false, orderType));
		}
		assertEq(veranta.getPendingOrder(address(position)).length, 3);
	}

	// ─── TP/SL at open (ported) ─────────────────────────────────────────────────

	/// The manager's take-profit and stop-loss are the trade's risk limits: Veranta must get them as set, and the
	/// operator's fill must keep them.
	function test_openTrade_carriesTpSlToVeranta_andKeepsThemThroughTheFill() public {
		VerantaPerpPositionV2 position = _createPosition();
		// short at $2,500: take profit $2,200, stop $2,700
		bytes memory open = abi.encode(
			uint8(VerantaPerpPositionV2.Action.OpenTrade),
			abi.encode(ETH_PAIR, uint256(1_000e6), uint256(2e10), false, uint256(2_500e10), uint256(1e10), uint8(0), uint256(2_200e10), uint256(2_700e10))
		);
		vm.expectEmit(address(position));
		emit VerantaPerpPositionV2.TpSlRequested(ETH_PAIR, 2_200e10, 2_700e10);
		_callFunded(position, 1_000e6, open);

		IVerantaMulticall.PendingOrder[] memory pending = veranta.getPendingOrder(address(position));
		assertEq(pending.length, 1);
		assertEq(pending[0].orderInfo.trade.tp, 2_200e10);
		assertEq(pending[0].orderInfo.trade.sl, 2_700e10);

		veranta.fillPending(2_500e10);
		IVerantaTradingRouter.Trade memory t = veranta.openTrades(address(position), ETH_PAIR, 0);
		assertEq(t.tp, 2_200e10);
		assertEq(t.sl, 2_700e10);
	}

	// ─── valuation: the linear decomposition (ported) ───────────────────────────

	function test_shortHedge_gavFlatAtEntry_thenTracksPriceInverse() public {
		VerantaPerpPositionV2 position = _createPosition();
		_openStandardTrade(position, false);
		veranta.fillPending(2_500e10); // coinExposure = 1000×2 / 2500 = 0.8 ETH
		assertEq(comptroller.calcGav(), 10_000e6);
		tethFeed.setAnswer(3_000e8);
		assertEq(comptroller.calcGav(), 9_600e6);
		tethFeed.setAnswer(2_000e8);
		assertEq(comptroller.calcGav(), 10_400e6);
	}

	function test_longTrade_gavTracksPrice() public {
		VerantaPerpPositionV2 position = _createPosition();
		_openStandardTrade(position, true);
		veranta.fillPending(2_500e10);
		assertEq(comptroller.calcGav(), 10_000e6);
		tethFeed.setAnswer(3_000e8);
		assertEq(comptroller.calcGav(), 10_400e6);
		tethFeed.setAnswer(2_000e8);
		assertEq(comptroller.calcGav(), 9_600e6);
	}

	function test_accruedFeesReduceValue_fundingCreditIncreasesIt() public {
		VerantaPerpPositionV2 position = _createPosition();
		_openStandardTrade(position, false);
		veranta.fillPending(2_500e10);
		veranta.setRolloverFee(0, 50e6);
		veranta.setFundingFee(ETH_PAIR, 0, int256(10e6));
		assertEq(comptroller.calcGav(), 9_940e6);
		veranta.setFundingFee(ETH_PAIR, 0, int256(-30e6));
		assertEq(comptroller.calcGav(), 9_980e6);
	}

	function test_delta_neutral_pairIsFlatThroughPriceMoves() public {
		VerantaPerpPositionV2 position = _createPosition();
		_openStandardTrade(position, false);
		veranta.fillPending(2_500e10);
		teth.mint(address(comptroller.vault()), 0.8e18);
		vm.prank(manager);
		comptroller.addTrackedAsset(address(teth));
		uint256 gavAt2500 = comptroller.calcGav();
		tethFeed.setAnswer(3_000e8);
		assertEq(comptroller.calcGav(), gavAt2500);
		tethFeed.setAnswer(2_000e8);
		assertEq(comptroller.calcGav(), gavAt2500);
	}

	function test_shortBeyondLiquidation_floorsAtZero_spotLegKeepsGains() public {
		VerantaPerpPositionV2 position = _createPosition();
		_openStandardTrade(position, false);
		veranta.fillPending(2_500e10);
		teth.mint(address(comptroller.vault()), 0.8e18);
		vm.prank(manager);
		comptroller.addTrackedAsset(address(teth));
		tethFeed.setAnswer(4_000e8);
		assertEq(comptroller.calcGav(), 12_200e6);
	}

	function test_closeTrade_refundsAndGavHolds() public {
		VerantaPerpPositionV2 position = _createPosition();
		_openStandardTrade(position, false);
		veranta.fillPending(2_500e10);
		_closeAll(position);
		assertEq(usdc.balanceOf(address(position)), 1_000e6);
		assertEq(comptroller.calcGav(), 10_000e6);
	}

	function test_twoTradesOnOnePair_bothValued() public {
		VerantaPerpPositionV2 position = _createPosition();
		_openStandardTrade(position, false);
		veranta.fillPending(2_500e10); // slot 0
		_openStandardTrade(position, false);
		veranta.fillPending(2_500e10); // slot 1
		assertEq(comptroller.calcGav(), 10_000e6);
		tethFeed.setAnswer(3_000e8); // 2 × 0.8 ETH short → −800
		assertEq(comptroller.calcGav(), 9_200e6);
	}

	/// A resting order can only come from the account's own call, so its pair is listed first by an open through the
	/// account.
	function test_restingLimitOrder_valuedAtEscrow() public {
		VerantaPerpPositionV2 position = _createPosition();
		_openStandardTrade(position, false);
		_callFunded(position, 600e6, abi.encode(uint8(VerantaPerpPositionV2.Action.ReturnToVault), abi.encode(uint256(0))));
		veranta.pushLimitOrder(address(position), ETH_PAIR, 0, 600e6);
		assertEq(usdc.balanceOf(address(position)), 0);
		assertEq(comptroller.calcGav(), 10_000e6);
		_call(position, abi.encode(uint8(VerantaPerpPositionV2.Action.CancelLimitOrder), abi.encode(ETH_PAIR, uint256(0))));
		assertEq(usdc.balanceOf(address(position)), 600e6);
		assertEq(comptroller.calcGav(), 10_000e6);
	}

	// ─── held pairs: the list and its prune ─────────────────────────────────────

	function test_openTrade_listsThePairBeforeTheFill() public {
		VerantaPerpPositionV2 position = _createPosition();
		vm.expectEmit(address(position));
		emit VerantaPerpPositionV2.HeldPairAdded(ETH_PAIR);
		_openStandardTrade(position, false);
		uint256[] memory held = position.heldPairs();
		assertEq(held.length, 1);
		assertEq(held[0], ETH_PAIR);
		assertEq(comptroller.calcGav(), 10_000e6, 'pending escrow valued');
		veranta.fillPending(2_500e10);
		assertEq(position.heldPairs().length, 1);
		assertEq(comptroller.calcGav(), 10_000e6);
	}

	function test_listMode_readsOnlyListedPairs() public {
		veranta.setPairsCount(135);
		VerantaPerpPositionV2 position = _createPosition();
		_openStandardTrade(position, false);
		veranta.fillPending(2_500e10);
		vm.expectCall(address(veranta), abi.encodeWithSelector(veranta.openTradesCount.selector), 1);
		vm.expectCall(address(veranta), abi.encodeWithSelector(veranta.openTrades.selector), 1);
		position.getManagedAssets();
	}

	/// Automation on changes nothing in what valuation reads: the listed pairs, never every Veranta pair. The walk cost
	/// about 3.85M gas per valuation at 249 pairs and kept KalyFund's add out of one transaction (2026-12-14).
	function test_automationOn_readsOnlyListedPairs() public {
		veranta.setPairsCount(135);
		VerantaPerpPositionV2 position = _createPosition();
		_keeperOpen(position, ETH_PAIR, false);
		veranta.fillPending(2_500e10);
		vm.expectCall(address(veranta), abi.encodeWithSelector(veranta.openTradesCount.selector), 1);
		vm.expectCall(address(veranta), abi.encodeWithSelector(veranta.openTrades.selector), 1);
		position.getManagedAssets();
	}

	function test_automationOn_withNothingHeld_readsNoPair() public {
		veranta.setPairsCount(135);
		VerantaPerpPositionV2 position = _createPosition();
		_setAutopilot(position);
		vm.expectCall(address(veranta), abi.encodeWithSelector(veranta.openTradesCount.selector), 0);
		position.getManagedAssets();
	}

	function test_keeperOpenedTrade_isListedBeforeTheFill_andValued() public {
		perpConfig.setPairAsset(OTHER_PAIR, address(teth));
		VerantaPerpPositionV2 position = _createPosition();
		_keeperOpen(position, OTHER_PAIR, false);
		assertEq(position.heldPairs().length, 1, 'listed before the fill');
		assertEq(position.heldPairs()[0], OTHER_PAIR);
		assertEq(comptroller.calcGav(), 10_000e6, 'the pending order at its collateral');
		veranta.fillPending(2_500e10);
		assertEq(comptroller.calcGav(), 10_000e6);
		tethFeed.setAnswer(3_000e8);
		assertEq(comptroller.calcGav(), 9_600e6, 'the short is valued from the list');
	}

	function test_removeAutopilot_keepsTheKeepersTradeListedAndValued() public {
		perpConfig.setPairAsset(OTHER_PAIR, address(teth));
		VerantaPerpPositionV2 position = _createPosition();
		_keeperOpen(position, OTHER_PAIR, false);
		veranta.fillPending(2_500e10);
		vm.expectEmit(address(position));
		emit VerantaPerpPositionV2.AutopilotRemoved(keeper);
		_call(position, abi.encode(uint8(VerantaPerpPositionV2.Action.RemoveAutopilot), ''));
		assertEq(position.activeDelegate(), address(0));
		assertEq(position.autopilotExpiry(), 0);
		assertEq(position.heldPairs().length, 1);
		tethFeed.setAnswer(3_000e8);
		assertEq(comptroller.calcGav(), 9_600e6);
	}

	/// One keeper at most: after a rotation in the config and the manager's next SetAutopilot, the old keeper is refused.
	function test_setAutopilot_rotationReplacesTheKeeper() public {
		VerantaPerpPositionV2 position = _createPosition();
		_callFunded(position, 1_000e6, abi.encode(uint8(VerantaPerpPositionV2.Action.SetAutopilot), abi.encode(block.timestamp + 30 days)));
		address keeper2 = makeAddr('keeper2');
		perpConfig.setAutopilotKeeper(keeper2);
		assertEq(position.activeDelegate(), keeper, 'the keeper the manager opted in to, until the manager renews');
		vm.expectEmit(address(position));
		emit VerantaPerpPositionV2.AutopilotSet(keeper2, block.timestamp + 30 days);
		_setAutopilot(position);
		assertEq(position.activeDelegate(), keeper2);
		vm.prank(keeper);
		vm.expectRevert(VerantaPerpPositionV2.OnlyKeeper.selector);
		position.receiveCallFromKeeper(_open(ETH_PAIR, false, 0));
		vm.prank(keeper2);
		position.receiveCallFromKeeper(_open(ETH_PAIR, false, 0));
		assertEq(position.heldPairs().length, 1);
	}

	function test_setAutopilot_sameKeeperJustRenews() public {
		VerantaPerpPositionV2 position = _createPosition();
		_setAutopilot(position);
		uint256 expiry = block.timestamp + 60 days;
		_call(position, abi.encode(uint8(VerantaPerpPositionV2.Action.SetAutopilot), abi.encode(expiry)));
		assertEq(position.autopilotExpiry(), expiry);
		assertEq(position.activeDelegate(), keeper);
	}

	function test_prune_dropsAnEmptyPairAfterCancel() public {
		VerantaPerpPositionV2 position = _createPosition();
		_openStandardTrade(position, false);
		vm.expectEmit(address(position));
		emit VerantaPerpPositionV2.HeldPairRemoved(ETH_PAIR);
		_call(position, abi.encode(uint8(VerantaPerpPositionV2.Action.CancelPendingMarketOrder), abi.encode(uint256(1))));
		assertEq(position.heldPairs().length, 0);
	}

	/// Review focus 3: a pair with only a resting limit order stays listed.
	function test_prune_keepsAPairWithALimitOrderOnly() public {
		VerantaPerpPositionV2 position = _createPosition();
		_openStandardTrade(position, false);
		_callFunded(position, 600e6, abi.encode(uint8(VerantaPerpPositionV2.Action.ReturnToVault), abi.encode(uint256(0))));
		veranta.pushLimitOrder(address(position), ETH_PAIR, 0, 600e6);
		_call(position, abi.encode(uint8(VerantaPerpPositionV2.Action.CancelPendingMarketOrder), abi.encode(uint256(1))));
		assertEq(position.heldPairs().length, 1, 'kept: a limit order rests on it');
		assertEq(comptroller.calcGav(), 10_000e6);
		_call(position, abi.encode(uint8(VerantaPerpPositionV2.Action.CancelLimitOrder), abi.encode(ETH_PAIR, uint256(0))));
		assertEq(position.heldPairs().length, 0, 'pruned once empty');
	}

	function test_prune_keepsAPairWithAnOpenTrade() public {
		VerantaPerpPositionV2 position = _createPosition();
		_openStandardTrade(position, false);
		veranta.fillPending(2_500e10);
		_call(position, abi.encode(uint8(VerantaPerpPositionV2.Action.ReturnToVault), abi.encode(uint256(0)))); // any action prunes
		assertEq(position.heldPairs().length, 1);
	}

	// ─── a held pair without a mapping (spec §3.2) ──────────────────────────────

	function test_unmappedHeldPair_revertsValuation_closeStillWorks() public {
		VerantaPerpPositionV2 position = _createPosition();
		_openStandardTrade(position, false);
		veranta.fillPending(2_500e10);
		perpConfig.setPairAsset(ETH_PAIR, address(0));
		vm.expectRevert(abi.encodeWithSelector(VerantaPerpPositionV2.PairUnmapped.selector, ETH_PAIR));
		position.getManagedAssets();
		vm.expectRevert(abi.encodeWithSelector(VerantaPerpPositionV2.PairUnmapped.selector, ETH_PAIR));
		comptroller.calcGav();
		// closing is risk-reducing and moves nothing out of the vault: unpriced, so it still works
		_closeAll(position);
		assertEq(usdc.balanceOf(address(position)), 1_000e6);
		assertEq(comptroller.calcGav(), 10_000e6);
	}

	/// A pair that holds nothing is never read, mapped or not, Automation on included.
	function test_unmappedPair_withNothingHeld_doesNotRevert() public {
		VerantaPerpPositionV2 position = _createPosition();
		_setAutopilot(position);
		perpConfig.setPairAsset(ETH_PAIR, address(0));
		position.getManagedAssets();
		assertEq(comptroller.calcGav(), 10_000e6);
	}

	function test_unmappedPair_withOnlyALimitOrder_revertsToo() public {
		VerantaPerpPositionV2 position = _createPosition();
		_openStandardTrade(position, false);
		_callFunded(position, 600e6, abi.encode(uint8(VerantaPerpPositionV2.Action.ReturnToVault), abi.encode(uint256(0))));
		veranta.pushLimitOrder(address(position), ETH_PAIR, 0, 600e6);
		_call(position, abi.encode(uint8(VerantaPerpPositionV2.Action.CancelPendingMarketOrder), abi.encode(uint256(1))));
		perpConfig.setPairAsset(ETH_PAIR, address(0));
		vm.expectRevert(abi.encodeWithSelector(VerantaPerpPositionV2.PairUnmapped.selector, ETH_PAIR));
		position.getManagedAssets();
	}

	// ─── a trade that can't be read (security review 2026-09-24, M-3) ───────────

	/// Valuation fails closed: a counted trade whose slot read reverts (e.g. after a Veranta upgrade) makes the
	/// valuation revert. Skipping it would drop the trade out of GAV with nothing to show for it.
	function test_m3_unreadableTradeSlotMustNotVanishFromGav() public {
		VerantaPerpPositionV2 position = _createPosition();
		_openStandardTrade(position, true);
		veranta.fillPending(2_500e10);
		tethFeed.setAnswer(3_000e8); // +20% on the 2× long: the 1,000 collateral is worth 1,400
		assertEq(comptroller.calcGav(), 10_400e6);

		vm.mockCallRevert(address(veranta), abi.encodeCall(veranta.openTrades, (address(position), ETH_PAIR, 0)), 'upgraded');
		vm.expectRevert(abi.encodeWithSelector(VerantaPerpPositionV2.ValuationIncomplete.selector, ETH_PAIR));
		position.getManagedAssets();
		vm.expectRevert(abi.encodeWithSelector(VerantaPerpPositionV2.ValuationIncomplete.selector, ETH_PAIR));
		comptroller.calcGav();
	}

	// ─── what skips pricing (security review 2026-09-24, H-1) ───────────────────

	/// @dev A filled 2× short whose coin leg can't be priced: the tETH feed is one second past its 7-day heartbeat.
	///      `stale` is the revert any priced action on the account must hit.
	function _shortOnAStaleFeed() internal returns (VerantaPerpPositionV2 position, bytes memory stale) {
		position = _createPosition();
		_openStandardTrade(position, false);
		veranta.fillPending(2_500e10);
		uint256 updatedAt = block.timestamp - 7 days - 1;
		tethFeed.setUpdatedAt(updatedAt);
		stale = abi.encodeWithSelector(ValueInterpreter.StalePrice.selector, address(teth), updatedAt);
	}

	/// The stale-price pass is for cutting risk only. SetAutopilot takes nothing from the vault but isn't
	/// risk-reducing, so it is priced (and reaches the fund's policies) like any other action; the close still passes.
	function test_h1_nonRiskReducingActionIsStillPricedWhileStale() public {
		(VerantaPerpPositionV2 position, bytes memory stale) = _shortOnAStaleFeed();
		(address[] memory noAssets, uint256[] memory noAmounts) = _none();
		bytes memory setAutopilot = abi.encode(uint8(VerantaPerpPositionV2.Action.SetAutopilot), abi.encode(block.timestamp + 1 days));
		vm.prank(manager);
		vm.expectRevert(stale);
		comptroller.callOnExternalPosition(address(position), noAssets, noAmounts, noAssets, setAutopilot);

		_closeAll(position);
		assertEq(usdc.balanceOf(address(position)), 1_000e6);
	}

	/// A close that also takes USDC out of the vault moves fund value into the account, so it is priced like an
	/// open whatever the action says of itself; the same close with nothing from the vault still passes.
	function test_h1_riskReducingActionWithVaultOutflow_isStillPriced() public {
		(VerantaPerpPositionV2 position, bytes memory stale) = _shortOnAStaleFeed();
		(address[] memory assets, uint256[] memory amounts) = _usdc(1e6);
		(address[] memory noAssets,) = _none();
		bytes memory close =
			abi.encode(uint8(VerantaPerpPositionV2.Action.CloseTrade), abi.encode(ETH_PAIR, uint256(0), uint256(1_000e6), uint256(2_500e10)));
		vm.prank(manager);
		vm.expectRevert(stale);
		comptroller.callOnExternalPosition(address(position), assets, amounts, noAssets, close);

		_closeAll(position);
		assertEq(usdc.balanceOf(address(position)), 1_000e6);
	}

	// ─── close costs in NAV (spec §3.3) ─────────────────────────────────────────

	/// 2× short of 1,000 USDC = 2,000 size. Close fee: the higher of Veranta's close maker (0.01%) and taker
	/// (0.045%) rates, so open-interest skew can't move it (2026-10-08); plus the 0.05% spread → 0.095% → 1.9 USDC
	function test_closeCost_higherOfMakerAndTakerPlusSpread() public {
		veranta.setCloseFees(ETH_PAIR, 1e8, 4.5e8);
		veranta.setSpreadP(ETH_PAIR, 5e8);
		VerantaPerpPositionV2 position = _createPosition();
		_openStandardTrade(position, false);
		veranta.fillPending(2_500e10);
		assertEq(comptroller.calcGav(), 10_000e6 - 1.9e6);
		tethFeed.setAnswer(3_000e8); // the deduction stays put while the price moves
		assertEq(comptroller.calcGav(), 9_600e6 - 1.9e6);
	}

	function test_closeCost_makerAboveTaker_takesTheMaker() public {
		veranta.setCloseFees(ETH_PAIR, 3e8, 1e8);
		VerantaPerpPositionV2 position = _createPosition();
		_openStandardTrade(position, false);
		veranta.fillPending(2_500e10);
		assertEq(comptroller.calcGav(), 10_000e6 - 0.6e6, '0.03% of 2,000');
	}

	function test_closeCost_longsPayItToo() public {
		veranta.setCloseFees(ETH_PAIR, 1e8, 1e8);
		veranta.setSpreadP(ETH_PAIR, 1e8);
		VerantaPerpPositionV2 position = _createPosition();
		_openStandardTrade(position, true);
		veranta.fillPending(2_500e10);
		assertEq(comptroller.calcGav(), 10_000e6 - 0.4e6);
	}

	function test_closeCost_perTrade() public {
		veranta.setCloseFees(ETH_PAIR, 1e8, 1e8);
		VerantaPerpPositionV2 position = _createPosition();
		_openStandardTrade(position, false);
		veranta.fillPending(2_500e10);
		_openStandardTrade(position, true);
		veranta.fillPending(2_500e10);
		assertEq(comptroller.calcGav(), 10_000e6 - 0.4e6, 'two trades of 2,000 size at 0.01% each');
	}

	/// Gas (2026-10-08): the pair's cost rates are read once per pair, not once per trade.
	function test_closeCost_ratesReadOncePerPair() public {
		veranta.setCloseFees(ETH_PAIR, 1e8, 4.5e8);
		VerantaPerpPositionV2 position = _createPosition();
		_openStandardTrade(position, false);
		veranta.fillPending(2_500e10);
		_openStandardTrade(position, true);
		veranta.fillPending(2_500e10);
		vm.expectCall(address(veranta), abi.encodeWithSelector(veranta.pairs.selector), 1);
		vm.expectCall(address(veranta), abi.encodeWithSelector(veranta.additionalPairParams2.selector), 1);
		position.getManagedAssets();
	}

	function test_closeCost_pendingOrderPaysNone() public {
		veranta.setCloseFees(ETH_PAIR, 1e8, 1e8);
		veranta.setSpreadP(ETH_PAIR, 1e8);
		VerantaPerpPositionV2 position = _createPosition();
		_openStandardTrade(position, false);
		assertEq(comptroller.calcGav(), 10_000e6, 'escrow at face value until the fill');
	}

	/// Review focus 5: a trade past liquidation stays signed math; the position floors at zero.
	function test_closeCost_deepLoser_floorsAtZero() public {
		veranta.setCloseFees(ETH_PAIR, 1e8, 1e8);
		veranta.setSpreadP(ETH_PAIR, 1e8);
		VerantaPerpPositionV2 position = _createPosition();
		_openStandardTrade(position, false);
		veranta.fillPending(2_500e10);
		tethFeed.setAnswer(5_000e8); // the 2× short lost 2,000 on 1,000 collateral
		// the legs still carry the deduction: managed USDC = 1,000 + 2,000 − 0.4 (0.02% of 2,000); debt 0.8 tETH
		(address[] memory assets, uint256[] memory amounts) = position.getManagedAssets();
		assertEq(assets.length, 1);
		assertEq(amounts[0], 2_999.6e6);
		(assets, amounts) = position.getDebtAssets();
		assertEq(assets[0], address(teth));
		assertEq(amounts[0], 0.8e18);
		assertEq(comptroller.calcGav(), 9_000e6, 'position floors at zero, nothing reverts');
	}

	// ─── add margin (spec §4) ───────────────────────────────────────────────────

	function _addMargin(VerantaPerpPositionV2 position, uint256 amount, uint256 fee) internal {
		bytes[] memory packets = new bytes[](1);
		packets[0] = hex'beef';
		_callFunded(
			position,
			amount,
			abi.encode(uint8(VerantaPerpPositionV2.Action.AddMargin), abi.encode(ETH_PAIR, uint256(0), amount, packets, uint8(1), fee))
		);
	}

	function test_addMargin_movesVaultUsdcIntoTheTrade_andPaysTheFee() public {
		VerantaPerpPositionV2 position = _createPosition();
		_openStandardTrade(position, false);
		veranta.fillPending(2_500e10);
		vm.deal(address(position), 10);
		vm.expectEmit(address(position));
		emit VerantaPerpPositionV2.MarginAdded(ETH_PAIR, 0, 100e6);
		_addMargin(position, 100e6, 1);
		uint256 venueFee = (uint256(100e6) * 3) / 10_000; // the mock's deposit fee
		assertEq(veranta.openTrades(address(position), ETH_PAIR, 0).initialPosToken, 1_100e6 - venueFee);
		assertEq(usdc.balanceOf(address(position)), 0, 'all of it went into the trade');
		assertEq(veranta.marginFeesPaid(), 1, 'the verification fee, in ETH');
		assertEq(address(position).balance, 9);
		assertEq(comptroller.calcGav(), 10_000e6 - venueFee);
	}

	function test_addMargin_withoutEthForTheFee_reverts() public {
		VerantaPerpPositionV2 position = _createPosition();
		_openStandardTrade(position, false);
		veranta.fillPending(2_500e10);
		(address[] memory assets, uint256[] memory amounts) = _usdc(100e6);
		(address[] memory noAssets,) = _none();
		bytes memory data = abi.encode(
			uint8(VerantaPerpPositionV2.Action.AddMargin), abi.encode(ETH_PAIR, uint256(0), uint256(100e6), new bytes[](0), uint8(1), uint256(1))
		);
		vm.prank(manager);
		vm.expectRevert(abi.encodeWithSelector(VerantaPerpPositionV2.FeeBalanceTooLow.selector, uint256(1), uint256(0)));
		comptroller.callOnExternalPosition(address(position), assets, amounts, noAssets, data);
	}

	function test_addMargin_zeroFeeNeedsNoEth() public {
		VerantaPerpPositionV2 position = _createPosition();
		_openStandardTrade(position, true);
		veranta.fillPending(2_500e10);
		_addMargin(position, 50e6, 0);
		assertGt(veranta.openTrades(address(position), ETH_PAIR, 0).initialPosToken, 1_000e6);
	}

	function test_receive_acceptsEth_andItStaysOutOfNav() public {
		VerantaPerpPositionV2 position = _createPosition();
		(bool ok,) = address(position).call{value: 1 ether}('');
		assertTrue(ok);
		assertEq(comptroller.calcGav(), 10_000e6);
	}

	/// The fee float isn't stuck (2026-10-08): ReturnEth sends all of the account's ETH to the fund owner,
	/// who paid it in (the terminal's top-up); it was never part of NAV.
	function test_returnEth_sendsTheFeeFloatToTheFundOwner() public {
		VerantaPerpPositionV2 position = _createPosition();
		vm.deal(address(position), 1 ether + 7);
		uint256 before = manager.balance;
		vm.expectEmit(address(position));
		emit VerantaPerpPositionV2.EthReturned(manager, 1 ether + 7);
		_call(position, abi.encode(uint8(VerantaPerpPositionV2.Action.ReturnEth), ''));
		assertEq(address(position).balance, 0);
		assertEq(manager.balance, before + 1 ether + 7);
		assertEq(comptroller.calcGav(), 10_000e6);
	}

	// ─── autopilot, custody, referral (ported) ──────────────────────────────────

	/// The account gives nobody a delegation on Veranta: only its own calls place its trades, which is what lets valuation
	/// read the listed pairs alone.
	function test_setAutopilot_recordsTheKeeper_andSetsNoVerantaDelegation() public {
		VerantaPerpPositionV2 position = _createPosition();
		uint256 expiry = block.timestamp + 90 days;
		vm.expectEmit(address(position));
		emit VerantaPerpPositionV2.AutopilotSet(keeper, expiry);
		_call(position, abi.encode(uint8(VerantaPerpPositionV2.Action.SetAutopilot), abi.encode(expiry)));
		assertEq(position.activeDelegate(), keeper);
		assertEq(position.autopilotExpiry(), expiry);
		(bool enabled,) = veranta.multipleDelegations(address(position), keeper);
		assertFalse(enabled);
		vm.prank(keeper);
		vm.expectRevert('MockVeranta: not delegated');
		veranta.delegatedAction(address(position), '');
		_call(position, abi.encode(uint8(VerantaPerpPositionV2.Action.RemoveAutopilot), ''));
		assertEq(position.activeDelegate(), address(0));
		assertEq(position.autopilotExpiry(), 0);
	}

	function test_setAutopilot_refusesAnExpiryNotInTheFuture() public {
		VerantaPerpPositionV2 position = _createPosition();
		(address[] memory noAssets, uint256[] memory noAmounts) = _none();
		vm.prank(manager);
		vm.expectRevert(abi.encodeWithSelector(VerantaPerpPositionV2.ExpiryNotInFuture.selector, block.timestamp));
		comptroller.callOnExternalPosition(
			address(position), noAssets, noAmounts, noAssets, abi.encode(uint8(VerantaPerpPositionV2.Action.SetAutopilot), abi.encode(block.timestamp))
		);
	}

	// ─── the keeper's entry point (spec 2026-12-14 §3) ──────────────────────────

	function test_keeper_onlyTheKeeper_andOnlyWhileAutomationIsOn() public {
		VerantaPerpPositionV2 position = _createPosition();
		vm.prank(keeper);
		vm.expectRevert(VerantaPerpPositionV2.OnlyKeeper.selector);
		position.receiveCallFromKeeper(_open(ETH_PAIR, false, 0));

		_callFunded(position, 1_000e6, abi.encode(uint8(VerantaPerpPositionV2.Action.SetAutopilot), abi.encode(block.timestamp + 30 days)));
		vm.prank(manager);
		vm.expectRevert(VerantaPerpPositionV2.OnlyKeeper.selector);
		position.receiveCallFromKeeper(_open(ETH_PAIR, false, 0));
		vm.prank(alice);
		vm.expectRevert(VerantaPerpPositionV2.OnlyKeeper.selector);
		position.receiveCallFromKeeper(_open(ETH_PAIR, false, 0));

		_call(position, abi.encode(uint8(VerantaPerpPositionV2.Action.RemoveAutopilot), ''));
		vm.prank(keeper);
		vm.expectRevert(VerantaPerpPositionV2.OnlyKeeper.selector);
		position.receiveCallFromKeeper(_open(ETH_PAIR, false, 0));
	}

	function test_keeper_refusedFromTheExpiryOn() public {
		VerantaPerpPositionV2 position = _createPosition();
		uint256 expiry = block.timestamp + 30 days;
		_callFunded(position, 2_000e6, abi.encode(uint8(VerantaPerpPositionV2.Action.SetAutopilot), abi.encode(expiry)));
		vm.warp(expiry - 1);
		vm.prank(keeper);
		position.receiveCallFromKeeper(_open(ETH_PAIR, false, 0));
		vm.warp(expiry);
		vm.prank(keeper);
		vm.expectRevert(abi.encodeWithSelector(VerantaPerpPositionV2.AutopilotExpired.selector, expiry));
		position.receiveCallFromKeeper(_open(ETH_PAIR, false, 0));
	}

	/// The keeper trades, it never moves funds or settings: every action but open, close and add margin is refused.
	function test_keeper_onlyOpenCloseAndAddMargin() public {
		VerantaPerpPositionV2 position = _createPosition();
		_callFunded(position, 1_000e6, abi.encode(uint8(VerantaPerpPositionV2.Action.SetAutopilot), abi.encode(block.timestamp + 30 days)));
		uint8[8] memory refused = [2, 3, 4, 5, 6, 7, 9, 42];
		for (uint256 i; i < refused.length; ++i) {
			vm.prank(keeper);
			vm.expectRevert(abi.encodeWithSelector(VerantaPerpPositionV2.KeeperActionNotAllowed.selector, refused[i]));
			position.receiveCallFromKeeper(abi.encode(refused[i], abi.encode(uint256(1_000e6))));
		}
		assertEq(usdc.balanceOf(address(position)), 1_000e6, 'nothing left the account');
	}

	function test_keeper_open_sameChecksAsTheManagers() public {
		VerantaPerpPositionV2 position = _createPosition();
		_callFunded(position, 1_000e6, abi.encode(uint8(VerantaPerpPositionV2.Action.SetAutopilot), abi.encode(block.timestamp + 30 days)));
		vm.prank(keeper);
		vm.expectRevert(abi.encodeWithSelector(VerantaPerpPositionV2.PairNotConfigured.selector, OTHER_PAIR));
		position.receiveCallFromKeeper(_open(OTHER_PAIR, false, 0));
		vm.prank(keeper);
		vm.expectRevert(abi.encodeWithSelector(VerantaPerpPositionV2.UnsupportedOrderType.selector, uint8(3)));
		position.receiveCallFromKeeper(_open(ETH_PAIR, false, 3));
		vm.expectEmit(address(position));
		emit VerantaPerpPositionV2.TradeOpened(ETH_PAIR, 1_000e6, 2e10, false, 0);
		vm.prank(keeper);
		position.receiveCallFromKeeper(_open(ETH_PAIR, false, 0));
		assertEq(usdc.balanceOf(address(position)), 0, 'the collateral went into the order');
	}

	function test_keeper_close_paysBackToTheAccount_andThePairIsDropped() public {
		VerantaPerpPositionV2 position = _createPosition();
		_keeperOpen(position, ETH_PAIR, false);
		veranta.fillPending(2_500e10);
		vm.expectEmit(address(position));
		emit VerantaPerpPositionV2.TradeClosed(ETH_PAIR, 0, 1_000e6);
		vm.prank(keeper);
		position.receiveCallFromKeeper(_close(1_000e6));
		assertEq(usdc.balanceOf(address(position)), 1_000e6);
		assertEq(position.heldPairs().length, 0, 'pruned after the keeper action, as after a manager action');
		assertEq(comptroller.calcGav(), 10_000e6);
	}

	/// Veranta takes a close of 0 collateral, never fills it and refuses the trade's other closes meanwhile (2026-10-11,
	/// ComptrollerLib.closesNothing): from the keeper it would block a liquidation.
	function test_keeper_close_ofNothing_isRefused() public {
		VerantaPerpPositionV2 position = _createPosition();
		_keeperOpen(position, ETH_PAIR, false);
		veranta.fillPending(2_500e10);
		vm.prank(keeper);
		vm.expectRevert(VerantaPerpPositionV2.ClosesNothing.selector);
		position.receiveCallFromKeeper(_close(0));
	}

	function test_keeper_addMargin_paysTheFeeItself_andLeavesTheAccountsEth() public {
		VerantaPerpPositionV2 position = _createPosition();
		_callFunded(position, 1_100e6, abi.encode(uint8(VerantaPerpPositionV2.Action.SetAutopilot), abi.encode(block.timestamp + 30 days)));
		vm.prank(keeper);
		position.receiveCallFromKeeper(_open(ETH_PAIR, false, 0));
		veranta.fillPending(2_500e10);
		vm.deal(address(position), 10);
		vm.deal(keeper, 1 ether);
		vm.expectEmit(address(position));
		emit VerantaPerpPositionV2.MarginAdded(ETH_PAIR, 0, 100e6);
		vm.prank(keeper);
		position.receiveCallFromKeeper{value: 1}(_margin(100e6, 1));
		uint256 venueFee = (uint256(100e6) * 3) / 10_000;
		assertEq(veranta.openTrades(address(position), ETH_PAIR, 0).initialPosToken, 1_100e6 - venueFee);
		assertEq(veranta.marginFeesPaid(), 1);
		assertEq(address(position).balance, 10, 'the fee float is the manager\'s');
		assertEq(usdc.balanceOf(address(position)), 0);
	}

	function test_keeper_valueMustBeExactlyTheFee() public {
		VerantaPerpPositionV2 position = _createPosition();
		_keeperOpen(position, ETH_PAIR, false);
		veranta.fillPending(2_500e10);
		vm.deal(keeper, 1 ether);
		vm.prank(keeper);
		vm.expectRevert(abi.encodeWithSelector(VerantaPerpPositionV2.WrongFee.selector, uint256(1), uint256(0)));
		position.receiveCallFromKeeper(_margin(100e6, 1));
		vm.prank(keeper);
		vm.expectRevert(abi.encodeWithSelector(VerantaPerpPositionV2.WrongFee.selector, uint256(0), uint256(1)));
		position.receiveCallFromKeeper{value: 1}(_close(1_000e6));
		vm.prank(keeper);
		vm.expectRevert(abi.encodeWithSelector(VerantaPerpPositionV2.WrongFee.selector, uint256(0), uint256(1)));
		position.receiveCallFromKeeper{value: 1}(_open(ETH_PAIR, false, 0));
	}

	function test_removeAutopilot_revertsWhenInactive() public {
		VerantaPerpPositionV2 position = _createPosition();
		(address[] memory noAssets, uint256[] memory noAmounts) = _none();
		vm.prank(manager);
		vm.expectRevert(VerantaPerpPositionV2.AutopilotNotActive.selector);
		comptroller.callOnExternalPosition(
			address(position), noAssets, noAmounts, noAssets, abi.encode(uint8(VerantaPerpPositionV2.Action.RemoveAutopilot), '')
		);
	}

	function test_returnToVault_onlyDestinationIsVault() public {
		VerantaPerpPositionV2 position = _createPosition();
		_openStandardTrade(position, false);
		_call(position, abi.encode(uint8(VerantaPerpPositionV2.Action.CancelPendingMarketOrder), abi.encode(uint256(1))));
		uint256 vaultBefore = usdc.balanceOf(address(comptroller.vault()));
		_call(position, abi.encode(uint8(VerantaPerpPositionV2.Action.ReturnToVault), abi.encode(uint256(1_000e6))));
		assertEq(usdc.balanceOf(address(comptroller.vault())), vaultBefore + 1_000e6);
		assertEq(usdc.balanceOf(address(position)), 0);
	}

	function test_receiveCallFromFund_onlyComptroller() public {
		VerantaPerpPositionV2 position = _createPosition();
		vm.prank(manager);
		vm.expectRevert(VerantaPerpPositionV2.OnlyComptroller.selector);
		position.receiveCallFromFund(abi.encode(uint8(VerantaPerpPositionV2.Action.ReturnToVault), abi.encode(uint256(1))));
	}

	function test_linkReferral_linksTheProtocolCodeAsThePosition() public {
		VerantaPerpPositionV2 position = _createPosition();
		perpConfig.setReferral(IVerantaReferral(address(veranta)), bytes32('frostydao'));
		_call(position, abi.encode(uint8(VerantaPerpPositionV2.Action.LinkReferral), ''));
		assertEq(veranta.traderReferralCodes(address(position)), bytes32('frostydao'));
	}

	function test_creation_linksTheConfigCode() public {
		perpConfig.setReferral(IVerantaReferral(address(veranta)), bytes32('frostydao'));
		VerantaPerpPositionV2 position = _createPosition();
		assertEq(veranta.traderReferralCodes(address(position)), bytes32('frostydao'));
	}

	function test_linkReferral_revertsUntilConfigured() public {
		VerantaPerpPositionV2 position = _createPosition();
		(address[] memory noAssets, uint256[] memory noAmounts) = _none();
		bytes memory link = abi.encode(uint8(VerantaPerpPositionV2.Action.LinkReferral), '');

		vm.prank(manager);
		vm.expectRevert(VerantaPerpPositionV2.ReferralNotConfigured.selector);
		comptroller.callOnExternalPosition(address(position), noAssets, noAmounts, noAssets, link);

		perpConfig.setReferral(IVerantaReferral(address(veranta)), bytes32(0)); // a referral contract, but no code set
		vm.prank(manager);
		vm.expectRevert(VerantaPerpPositionV2.ReferralNotConfigured.selector);
		comptroller.callOnExternalPosition(address(position), noAssets, noAmounts, noAssets, link);
	}

	function test_unknownAction_reverts() public {
		VerantaPerpPositionV2 position = _createPosition();
		(address[] memory noAssets, uint256[] memory noAmounts) = _none();
		vm.prank(manager);
		vm.expectRevert(VerantaPerpPositionV2.UnknownAction.selector);
		comptroller.callOnExternalPosition(address(position), noAssets, noAmounts, noAssets, abi.encode(uint8(42), ''));
	}

	/// The comptroller's liquidation sends CloseTrade (1) and ReturnToVault (6) and needs both risk-reducing.
	function test_isRiskReducing_exactSet() public {
		VerantaPerpPositionV2 position = _createPosition();
		bool[10] memory expected = [false, true, true, true, false, true, true, false, false, false];
		for (uint8 action; action < 10; ++action) {
			assertEq(position.isRiskReducing(abi.encode(action, '')), expected[action]);
		}
		assertEq(uint8(VerantaPerpPositionV2.Action.CloseTrade), 1);
		assertEq(uint8(VerantaPerpPositionV2.Action.ReturnToVault), 6);
		assertEq(uint8(VerantaPerpPositionV2.Action.AddMargin), 8);
		assertEq(uint8(VerantaPerpPositionV2.Action.ReturnEth), 9);
	}

	function test_factory_deploysAccountsBoundToTheSharedConfig() public {
		VerantaPerpPositionV2 position = _createPosition();
		assertEq(address(position.perpConfig()), address(perpConfig));
		assertEq(address(accountFactory.config()), address(perpConfig));
		assertEq(position.comptroller(), address(comptroller));
	}
}
