// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Pool} from "@uniswap/v4-core/src/libraries/Pool.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

import {TopOfBlockAuctionHook} from "src/hooks/TopOfBlockAuctionHook.sol";
import {PoolConfigurable} from "src/base/PoolConfigurable.sol";
import {ForgeTest} from "./utils/ForgeTest.sol";

/// @dev Pins what the auction does at its edges: who can move the proceeds, what happens to a bid nobody uses, and the
/// ways a winning bidder can hold up a block.
contract TopOfBlockAuctionBehaviourTest is ForgeTest {
    TopOfBlockAuctionHook internal hook;
    PoolKey internal poolKey;
    PoolId internal poolId;

    uint160 internal constant FLAGS = uint160(Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG);
    uint128 internal constant MIN_BID = 0.001 ether;
    ModifyLiquidityParams internal RANGE = ModifyLiquidityParams(-12000, 12000, 1e19, bytes32(0));

    address internal stranger = address(0x57A4);
    address internal alice = address(0xA11CE);

    function setUp() public {
        setUpForge();
        vm.roll(1000);

        hook = TopOfBlockAuctionHook(
            deployHookToNamespace(
                "src/hooks/TopOfBlockAuctionHook.sol:TopOfBlockAuctionHook", FLAGS, abi.encode(address(manager)), 0x70B
            )
        );

        poolKey = PoolKey(Currency.wrap(address(0)), currency1, 3000, 60, IHooks(address(hook)));
        poolId = poolKey.toId();

        hook.configure(poolKey, TopOfBlockAuctionHook.Config({leadBlocks: 1, minBid: MIN_BID}));
        manager.initialize(poolKey, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity{value: 50 ether}(poolKey, RANGE, ZERO_BYTES);
        vm.deal(address(swapRouter), 10 ether);
        vm.deal(alice, 10 ether);
    }

    function _bidAsRouter(uint256 amount) internal returns (uint256 target) {
        target = block.number + 1;
        vm.prank(address(swapRouter));
        hook.bid{value: amount}(poolKey, target);
    }

    function _wrapped(bytes memory reason) internal view returns (bytes memory) {
        return abi.encodeWithSelector(
            CustomRevert.WrappedError.selector,
            address(hook),
            IHooks.beforeSwap.selector,
            reason,
            abi.encodeWithSelector(Hooks.HookCallFailed.selector)
        );
    }

    /// @dev The fees the test contract's position has earned, read by poking it with a zero change.
    function _earnedByTheProvider() internal returns (int128) {
        ModifyLiquidityParams memory poke = RANGE;
        poke.liquidityDelta = 0;
        BalanceDelta delta = modifyLiquidityRouter.modifyLiquidity(poolKey, poke, ZERO_BYTES);
        return delta.amount0();
    }

    // The proceeds go to the pool, whoever calls.

    function test_aStrangerCannotSendTheProceedsToThemselves() public {
        uint256 target = _bidAsRouter(2 ether);
        vm.roll(target);
        swap(poolKey, true, -1e15, ZERO_BYTES);

        vm.prank(stranger);
        hook.distribute(poolKey);

        assertEq(stranger.balance, 0, "the caller of distribute receives nothing");
    }

    function test_distributedProceedsAreEarnedByTheLiquidityProvider() public {
        uint256 target = _bidAsRouter(2 ether);
        vm.roll(target);
        swap(poolKey, true, -1e15, ZERO_BYTES);

        // Collect what the swap itself earned, so the next poke shows only the donation.
        assertGt(_earnedByTheProvider(), 0);

        vm.prank(stranger);
        hook.distribute(poolKey);

        assertApproxEqAbs(uint256(uint128(_earnedByTheProvider())), 2 ether, 1e3, "the provider earned the bid");
    }

    function test_theDonationGoesToWhoeverHoldsLiquidityWhenDistributeRuns() public {
        uint256 target = _bidAsRouter(2 ether);
        vm.roll(target);
        swap(poolKey, true, -1e15, ZERO_BYTES);
        assertGt(_earnedByTheProvider(), 0);

        // A second position, same range and size, opened just before distribute runs.
        ModifyLiquidityParams memory late = RANGE;
        late.salt = bytes32(uint256(1));
        modifyLiquidityRouter.modifyLiquidity{value: 50 ether}(poolKey, late, ZERO_BYTES);

        hook.distribute(poolKey);

        ModifyLiquidityParams memory poke = late;
        poke.liquidityDelta = 0;
        int128 lateEarned = modifyLiquidityRouter.modifyLiquidity(poolKey, poke, ZERO_BYTES).amount0();
        assertApproxEqAbs(uint256(uint128(lateEarned)), 1 ether, 1e3, "the late position earns half of the bid");
        assertApproxEqAbs(uint256(uint128(_earnedByTheProvider())), 1 ether, 1e3, "the original earns the other half");
    }

    function test_distributeRevertsWhileThePoolHasNoLiquidityAndKeepsTheProceeds() public {
        uint256 target = _bidAsRouter(2 ether);
        vm.roll(target);
        swap(poolKey, true, -1e15, ZERO_BYTES);

        ModifyLiquidityParams memory out = RANGE;
        out.liquidityDelta = -1e19;
        modifyLiquidityRouter.modifyLiquidity(poolKey, out, ZERO_BYTES);

        vm.expectRevert(Pool.NoLiquidityToReceiveFees.selector);
        hook.distribute(poolKey);
        assertEq(hook.proceeds(poolId), 2 ether, "the proceeds wait for liquidity");

        modifyLiquidityRouter.modifyLiquidity{value: 50 ether}(poolKey, RANGE, ZERO_BYTES);
        hook.distribute(poolKey);
        assertEq(hook.proceeds(poolId), 0);
    }

    function test_aPoolWhoseFirstCurrencyIsNotNativeIsRejected() public {
        PoolKey memory erc20Pool = PoolKey(currency0, currency1, 3000, 60, IHooks(address(hook)));
        hook.configure(erc20Pool, TopOfBlockAuctionHook.Config({leadBlocks: 1, minBid: MIN_BID}));

        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(hook),
                IHooks.afterInitialize.selector,
                abi.encodeWithSelector(TopOfBlockAuctionHook.NativeCurrencyRequired.selector),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        manager.initialize(erc20Pool, SQRT_PRICE_1_1);
    }

    // A bid that is never used.

    function test_aWinningBidThatIsNeverUsedGoesToTheProvidersOnceTheBlockIsOver() public {
        uint256 target = _bidAsRouter(2 ether);

        vm.expectRevert(TopOfBlockAuctionHook.BlockNotOver.selector);
        hook.settleUnused(poolKey, target);

        vm.roll(target);
        vm.expectRevert(TopOfBlockAuctionHook.BlockNotOver.selector);
        hook.settleUnused(poolKey, target);

        vm.roll(target + 1);
        vm.prank(stranger);
        hook.settleUnused(poolKey, target);

        assertEq(hook.proceeds(poolId), 2 ether, "the forfeited bid joins the proceeds");
        (address bidder, uint128 amount) = hook.winnerOf(poolId, target);
        assertEq(bidder, address(0));
        assertEq(amount, 0);
        assertEq(hook.refunds(address(swapRouter)), 0, "and is not refundable");

        vm.expectRevert(TopOfBlockAuctionHook.NoUnusedBid.selector);
        hook.settleUnused(poolKey, target);

        hook.distribute(poolKey);
        assertEq(hook.proceeds(poolId), 0);
    }

    function test_aBidThatWasUsedCannotBeSettledAsUnused() public {
        uint256 target = _bidAsRouter(2 ether);
        vm.roll(target);
        swap(poolKey, true, -1e15, ZERO_BYTES);

        vm.roll(target + 1);
        vm.expectRevert(TopOfBlockAuctionHook.NoUnusedBid.selector);
        hook.settleUnused(poolKey, target);
        assertEq(hook.proceeds(poolId), 2 ether, "counted once, when the slot was taken");
    }

    function test_aBlockNobodyBidOnHasNothingToSettle() public {
        vm.roll(block.number + 3);
        vm.expectRevert(TopOfBlockAuctionHook.NoUnusedBid.selector);
        hook.settleUnused(poolKey, block.number - 1);
    }

    // How a winning bidder can hold up a block.

    function test_aWinnerWhoNeverSwapsBlocksEveryoneElseInThatBlock() public {
        vm.prank(alice);
        hook.bid{value: MIN_BID}(poolKey, block.number + 1);

        vm.roll(block.number + 1);
        vm.expectRevert(_wrapped(abi.encodeWithSelector(TopOfBlockAuctionHook.SlotBelongsTo.selector, alice)));
        swap(poolKey, true, -1e15, ZERO_BYTES);

        // The next block is open again, and the stalled bid is forfeited to the providers.
        vm.roll(block.number + 1);
        swap(poolKey, true, -1e15, ZERO_BYTES);
        hook.settleUnused(poolKey, block.number - 1);
        assertEq(hook.proceeds(poolId), MIN_BID, "stalling a block costs the minimum bid");
    }

    function test_aBidderWhoIsNotTheCallerOfThePoolManagerCannotSwapThroughARouter() public {
        // The hook compares the winner with the contract that called the PoolManager, which is the router, not the
        // person who sent the transaction through it.
        vm.prank(alice, alice);
        hook.bid{value: 1 ether}(poolKey, block.number + 1);

        vm.roll(block.number + 1);
        vm.prank(alice, alice);
        vm.expectRevert(_wrapped(abi.encodeWithSelector(TopOfBlockAuctionHook.SlotBelongsTo.selector, alice)));
        swap(poolKey, true, -1e15, ZERO_BYTES);
    }

    // Configuration.

    function test_theTermsCanBeOverwrittenUntilThePoolExistsAndNotAfter() public {
        PoolKey memory other = PoolKey(Currency.wrap(address(0)), currency1, 3000, 30, IHooks(address(hook)));
        hook.configure(other, TopOfBlockAuctionHook.Config({leadBlocks: 1, minBid: 1}));
        vm.prank(stranger);
        hook.configure(other, TopOfBlockAuctionHook.Config({leadBlocks: 9, minBid: 5 ether}));

        (uint32 lead, uint128 minBid) = hook.configOf(other.toId());
        assertEq(lead, 9, "the last caller before initialization sets the terms");
        assertEq(minBid, 5 ether);

        manager.initialize(other, SQRT_PRICE_1_1);
        vm.expectRevert(PoolConfigurable.PoolAlreadyInitialized.selector);
        hook.configure(other, TopOfBlockAuctionHook.Config({leadBlocks: 1, minBid: 1}));
    }

    function test_theLeadTimeIsAMinimumNotAnExactDistance() public {
        PoolKey memory other = PoolKey(Currency.wrap(address(0)), currency1, 3000, 30, IHooks(address(hook)));
        hook.configure(other, TopOfBlockAuctionHook.Config({leadBlocks: 3, minBid: MIN_BID}));
        manager.initialize(other, SQRT_PRICE_1_1);

        vm.expectRevert(abi.encodeWithSelector(TopOfBlockAuctionHook.BlockTooSoon.selector, block.number + 3));
        hook.bid{value: 1 ether}(other, block.number + 2);

        hook.bid{value: 1 ether}(other, block.number + 50);
        (address bidder,) = hook.winnerOf(other.toId(), block.number + 50);
        assertEq(bidder, address(this));
    }
}
