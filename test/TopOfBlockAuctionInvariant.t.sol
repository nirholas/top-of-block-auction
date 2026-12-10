// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {CommonBase} from "forge-std/Base.sol";
import {StdCheats} from "forge-std/StdCheats.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {TopOfBlockAuctionHook} from "src/hooks/TopOfBlockAuctionHook.sol";
import {ForgeTest} from "./utils/ForgeTest.sol";

/// @dev Drives the auction the way a block producer's mempool would: searchers bid ahead for blocks, get outbid and
/// withdraw, blocks arrive, two routers race for the first swap, unused bids are forfeited and proceeds donated. Every
/// action is wrapped so an expected refusal is recorded instead of ending the run, and every outcome is checked against
/// what the auction's rules say should have happened. Native currency is tracked in and out of the hook to the wei.
contract TopOfBlockAuctionHandler is CommonBase, StdCheats, StdUtils {
    TopOfBlockAuctionHook public immutable hook;
    PoolKey internal key;
    PoolId public immutable id;
    uint32 public immutable lead;
    uint128 public immutable minBid;

    /// @dev Bidders 0 and 1 are routers, which are the `sender` the hook sees on a swap and so can use a slot they win.
    /// Bidders 2 to 4 are plain accounts: they can win a block, never use it, and withdraw their refunds.
    address[5] public bidders;
    uint256 internal constant ROUTERS = 2;

    // Native currency into and out of the hook.
    uint256 public ghostIn;
    uint256 public ghostWithdrawn;
    uint256 public ghostDonated;

    mapping(address => uint256) public paid;
    mapping(address => uint256) public withdrawn;

    // Every block that ever received a bid, with the highest bid the handler saw accepted for it.
    uint256[] public blocks;
    mapping(uint256 => bool) public tracked;
    mapping(uint256 => uint256) public topBid;
    mapping(uint256 => address) public topBidder;
    mapping(uint256 => bool) public used;
    mapping(uint256 => bool) public forfeited;

    // Violations, recorded where they happen so a failure names the rule that broke.
    bool public BidRuleBroken;
    bool public OutbidPartyNotMadeWhole;
    bool public SomeoneTookAWinnersSlot;
    bool public WinnerRefusedTheirSlot;
    bool public OrdinarySwapRefused;
    bool public SlotPaidTheWrongAmount;
    bool public RefundNotPaidInFull;
    bool public SettleRuleBroken;
    bool public DistributeFailedWithLiquidity;
    bool public GhostPoolTookABid;

    uint256 public bidsPlaced;
    uint256 public bidsRefused;
    uint256 public outbids;
    uint256 public slotsUsed;
    uint256 public blockedSwaps;
    uint256 public ordinarySwaps;
    uint256 public refundsWithdrawn;
    uint256 public settled;
    uint256 public donations;

    constructor(TopOfBlockAuctionHook _hook, PoolKey memory _key, PoolSwapTest routerA, PoolSwapTest routerB) {
        hook = _hook;
        key = _key;
        id = _key.toId();
        (uint32 l, uint128 m) = _hook.configOf(id);
        lead = l;
        minBid = m;

        bidders[0] = address(routerA);
        bidders[1] = address(routerB);
        bidders[2] = address(0xB1D0);
        bidders[3] = address(0xB1D1);
        bidders[4] = address(0xB1D2);

        MockERC20 token = MockERC20(Currency.unwrap(_key.currency1));
        token.approve(address(routerA), type(uint256).max);
        token.approve(address(routerB), type(uint256).max);
    }

    receive() external payable {}

    function blockCount() external view returns (uint256) {
        return blocks.length;
    }

    function bidder(uint256 i) external view returns (address) {
        return bidders[i];
    }

    function poolKey() external view returns (PoolKey memory) {
        return key;
    }

    /// @dev Any bidder bids on any block from the current one to a few past the earliest it may target, with an amount
    /// from half the minimum to a full ether over the standing bid, so the too-soon, too-low and below-minimum refusals are
    /// exercised alongside the bids that stand.
    function bid(uint256 who, uint256 offset, uint256 amount) external {
        _bid(bidders[bound(who, 0, bidders.length - 1)], block.number + bound(offset, 0, lead + 3), amount);
    }

    /// @dev Contest a block that already has a standing winner and can still be bid on, so outbidding is common.
    function outbid(uint256 who, uint256 index, uint256 amount) external {
        if (blocks.length == 0) return;
        uint256 target = blocks[blocks.length - 1 - bound(index, 0, blocks.length - 1 < 3 ? blocks.length - 1 : 3)];
        if (target < block.number + lead) target = block.number + lead;
        _bid(bidders[bound(who, 0, bidders.length - 1)], target, amount);
    }

    function _bid(address from, uint256 target, uint256 amount) internal {
        (address prevBidder, uint128 prevAmount) = hook.winnerOf(id, target);
        // From half the minimum to an ether over the standing bid, so the range always holds bids below the minimum,
        // bids that lose or tie, and bids that win.
        amount = bound(amount, minBid / 2, uint256(prevAmount) + 1 ether);
        uint256 prevRefund = prevBidder == address(0) ? 0 : hook.refunds(prevBidder);
        bool shouldStand = target >= block.number + lead && amount >= minBid && amount > prevAmount;

        vm.deal(from, from.balance + amount);
        vm.prank(from);
        try hook.bid{value: amount}(key, target) {
            if (!shouldStand) BidRuleBroken = true;
            (address nowBidder, uint128 nowAmount) = hook.winnerOf(id, target);
            if (nowBidder != from || nowAmount != amount) BidRuleBroken = true;
            if (prevBidder != address(0)) {
                outbids++;
                if (hook.refunds(prevBidder) != prevRefund + prevAmount) OutbidPartyNotMadeWhole = true;
            }

            ghostIn += amount;
            paid[from] += amount;
            if (!tracked[target]) {
                tracked[target] = true;
                blocks.push(target);
            }
            topBid[target] = amount;
            topBidder[target] = from;
            bidsPlaced++;
        } catch {
            if (shouldStand) BidRuleBroken = true;
            bidsRefused++;
        }
    }

    /// @dev A bid on a key with no pool behind it. It must be refused: nothing could ever take it out of the hook.
    function bidOnAPoolThatDoesNotExist(uint256 who, uint256 offset, uint256 amount, uint8 spacing) external {
        address from = bidders[bound(who, 0, bidders.length - 1)];
        PoolKey memory ghost = key;
        ghost.tickSpacing = int24(int256(bound(spacing, 1, 59)));
        amount = bound(amount, 1, 5 ether);

        vm.deal(from, from.balance + amount);
        vm.prank(from);
        try hook.bid{value: amount}(ghost, block.number + bound(offset, 0, lead + 3)) {
            GhostPoolTookABid = true;
        } catch {}
    }

    function withdrawRefund(uint256 who) external {
        address to = bidders[bound(who, ROUTERS, bidders.length - 1)];
        uint256 owed = hook.refunds(to);
        uint256 before = to.balance;

        vm.prank(to);
        try hook.withdrawRefund() {
            if (owed == 0 || to.balance - before != owed || hook.refunds(to) != 0) RefundNotPaidInFull = true;
            ghostWithdrawn += owed;
            withdrawn[to] += owed;
            refundsWithdrawn++;
        } catch {
            if (owed != 0) RefundNotPaidInFull = true;
        }
    }

    function roll(uint256 blocksAhead) external {
        vm.roll(block.number + bound(blocksAhead, 1, 2));
    }

    /// @dev One router swaps a small amount in either direction. In a block with an unused winner only the winner may
    /// go, and going pays exactly the winning bid into the pool's proceeds. Anywhere else the swap is ordinary.
    function swap(uint256 which, bool zeroForOne, uint256 amount) external {
        _swap(PoolSwapTest(payable(bidders[bound(which, 0, ROUTERS - 1)])), zeroForOne, amount);
    }

    /// @dev The winning router turns up for its block. Without this a won slot is rarely used before the block ends.
    function takeTheSlot(bool zeroForOne, uint256 amount) external {
        (address winner,) = hook.winnerOf(id, block.number);
        if (winner != bidders[0] && winner != bidders[1]) return;
        _swap(PoolSwapTest(payable(winner)), zeroForOne, amount);
    }

    function _swap(PoolSwapTest router, bool zeroForOne, uint256 amount) internal {
        amount = bound(amount, 1e9, 1e16);

        (address winner, uint128 winning) = hook.winnerOf(id, block.number);
        bool guarded = winner != address(0) && !hook.slotTaken(id, block.number);
        bool mayGo = !guarded || winner == address(router);
        uint256 proceedsBefore = hook.proceeds(id);

        try router.swap{value: zeroForOne ? amount : 0}(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(amount),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        ) {
            if (!mayGo) SomeoneTookAWinnersSlot = true;
            if (guarded) {
                if (!hook.slotTaken(id, block.number) || hook.proceeds(id) != proceedsBefore + winning) {
                    SlotPaidTheWrongAmount = true;
                }
                used[block.number] = true;
                slotsUsed++;
            } else {
                if (hook.proceeds(id) != proceedsBefore) SlotPaidTheWrongAmount = true;
                ordinarySwaps++;
            }
        } catch {
            if (guarded && winner == address(router)) WinnerRefusedTheirSlot = true;
            else if (mayGo) OrdinarySwapRefused = true;
            else blockedSwaps++;
        }
    }

    /// @dev Settle one block that received a bid. It must succeed exactly when the block is over and its winner never
    /// swapped, and it must move exactly the winning bid into proceeds.
    function settleUnused(uint256 index) external {
        if (blocks.length == 0) return;
        uint256 target = blocks[bound(index, 0, blocks.length - 1)];
        bool shouldSettle = target < block.number && !used[target] && !forfeited[target];
        uint256 proceedsBefore = hook.proceeds(id);

        try hook.settleUnused(key, target) {
            if (!shouldSettle || hook.proceeds(id) != proceedsBefore + topBid[target]) SettleRuleBroken = true;
            (address left,) = hook.winnerOf(id, target);
            if (left != address(0)) SettleRuleBroken = true;
            forfeited[target] = true;
            settled++;
        } catch {
            if (shouldSettle) SettleRuleBroken = true;
        }
    }

    /// @dev The pool always holds in-range liquidity here, so any accrued proceeds must be donatable.
    function distribute() external {
        uint256 amount = hook.proceeds(id);
        uint256 before = address(hook).balance;

        try hook.distribute(key) {
            if (before - address(hook).balance != amount || hook.proceeds(id) != 0) {
                DistributeFailedWithLiquidity = true;
            }
            ghostDonated += amount;
            donations++;
        } catch {
            if (amount != 0) DistributeFailedWithLiquidity = true;
        }
    }
}

/// @dev Invariants of the top-of-block auction: every wei the hook holds is owed to a named party, the standing winner
/// is the highest bid, a bidder's money is always either refundable, standing, or paid to the pool, nobody but the
/// winner can take a guarded slot, and every refund, forfeit and donation that is due can actually be carried out.
/// The handler has ten actions, so runs are deeper than the repository default to let every run see outbids, used
/// slots, held-back swaps and forfeits.
/// forge-config: default.invariant.depth = 500
contract TopOfBlockAuctionInvariantTest is ForgeTest {
    TopOfBlockAuctionHook internal hook;
    TopOfBlockAuctionHandler internal handler;
    PoolKey internal poolKey;
    PoolId internal poolId;

    uint160 internal constant FLAGS = uint160(Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG);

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

        hook.configure(poolKey, TopOfBlockAuctionHook.Config({leadBlocks: 2, minBid: 0.001 ether}));
        manager.initialize(poolKey, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity{value: 100 ether}(
            poolKey, ModifyLiquidityParams(-12000, 12000, 2e19, bytes32(0)), ZERO_BYTES
        );

        PoolSwapTest second = new PoolSwapTest(IPoolManager(address(manager)));
        handler = new TopOfBlockAuctionHandler(hook, poolKey, swapRouter, second);
        MockERC20(Currency.unwrap(currency1)).transfer(address(handler), 1e24);
        vm.deal(address(handler), 1_000 ether);

        targetContract(address(handler));
    }

    /// @dev The hook holds exactly what came in through bids less what left through refunds and donations, and that
    /// sum is fully accounted for by refunds owed, proceeds awaiting donation and winning bids still standing.
    function invariant_everyWeiTheHookHoldsIsOwedToSomebody() public view {
        uint256 balance = address(hook).balance;
        assertEq(balance, handler.ghostIn() - handler.ghostWithdrawn() - handler.ghostDonated(), "native flows");

        uint256 owed = hook.proceeds(poolId);
        for (uint256 i; i < 5; i++) {
            owed += hook.refunds(handler.bidder(i));
        }
        uint256 n = handler.blockCount();
        for (uint256 i; i < n; i++) {
            uint256 b = handler.blocks(i);
            if (!handler.used(b) && !handler.forfeited(b)) owed += handler.topBid(b);
        }
        assertEq(balance, owed, "refunds + proceeds + standing bids");
    }

    /// @dev The recorded winner of every block is the highest bid accepted for it, until a forfeit clears it.
    function invariant_theStandingWinnerIsTheHighestBid() public view {
        uint256 n = handler.blockCount();
        for (uint256 i; i < n; i++) {
            uint256 b = handler.blocks(i);
            (address who, uint128 amount) = hook.winnerOf(poolId, b);
            if (handler.forfeited(b)) {
                assertEq(who, address(0), "a forfeited block keeps no winner");
                assertEq(amount, 0);
            } else {
                assertEq(who, handler.topBidder(b), "winner");
                assertEq(amount, handler.topBid(b), "winning amount");
            }
        }
    }

    /// @dev What each bidder paid in is exactly what they withdrew, plus what they can still withdraw, plus the
    /// blocks they won (standing, used or forfeited). Losing a bid never costs anything.
    function invariant_aBiddersMoneyIsAlwaysRefundableStandingOrPaid() public view {
        uint256 n = handler.blockCount();
        for (uint256 j; j < 5; j++) {
            address who = handler.bidder(j);
            uint256 won;
            for (uint256 i; i < n; i++) {
                uint256 b = handler.blocks(i);
                if (handler.topBidder(b) == who) won += handler.topBid(b);
            }
            assertEq(handler.paid(who), handler.withdrawn(who) + hook.refunds(who) + won, "bidder ledger");
        }
    }

    /// @dev The pool's proceeds, plus what has been donated, are exactly the winning bids of used and forfeited blocks.
    function invariant_proceedsAreExactlyTheBidsThatWerePaid() public view {
        uint256 paidToPool;
        uint256 n = handler.blockCount();
        for (uint256 i; i < n; i++) {
            uint256 b = handler.blocks(i);
            if (handler.used(b) || handler.forfeited(b)) paidToPool += handler.topBid(b);
        }
        assertEq(hook.proceeds(poolId) + handler.ghostDonated(), paidToPool, "proceeds");
    }

    /// @dev A block's slot is used at most once and a used block is never forfeited.
    function invariant_aSlotIsUsedOrForfeitedNeverBoth() public view {
        uint256 n = handler.blockCount();
        for (uint256 i; i < n; i++) {
            uint256 b = handler.blocks(i);
            assertFalse(handler.used(b) && handler.forfeited(b), "used and forfeited");
            assertEq(hook.slotTaken(poolId, b), handler.used(b), "slotTaken mirrors use");
        }
    }

    function invariant_everyActionFollowedTheAuctionRules() public view {
        assertFalse(handler.BidRuleBroken(), "a bid stood or was refused against the rules");
        assertFalse(handler.OutbidPartyNotMadeWhole(), "an outbid bidder was not credited in full");
        assertFalse(handler.SomeoneTookAWinnersSlot(), "a non-winner swapped first in a won block");
        assertFalse(handler.WinnerRefusedTheirSlot(), "the winner could not take their slot");
        assertFalse(handler.OrdinarySwapRefused(), "an unguarded swap was refused");
        assertFalse(handler.SlotPaidTheWrongAmount(), "using a slot moved the wrong proceeds");
        assertFalse(handler.RefundNotPaidInFull(), "a refund was not paid in full");
        assertFalse(handler.SettleRuleBroken(), "settleUnused broke its rule");
        assertFalse(handler.DistributeFailedWithLiquidity(), "distribute failed with liquidity in range");
        assertFalse(handler.GhostPoolTookABid(), "a bid on a pool that does not exist was accepted");
    }

    /// @dev From any reachable state, everything due can be paid out: every account withdraws its refunds in full,
    /// every unused past bid is forfeited, and the proceeds are donated. What is left in the hook is then only the
    /// standing bids on blocks still to come and the refunds owed to routers, which cannot receive native currency.
    function invariant_everythingDueCanBePaidOut() public {
        uint256 snapshot = vm.snapshotState();
        PoolKey memory key = handler.poolKey();

        uint256 stillHeld;
        for (uint256 j; j < 5; j++) {
            address who = handler.bidder(j);
            uint256 owed = hook.refunds(who);
            if (owed == 0) continue;
            if (j < 2) {
                stillHeld += owed;
                continue;
            }
            uint256 before = who.balance;
            vm.prank(who);
            hook.withdrawRefund();
            assertEq(who.balance - before, owed, "refund paid in full");
        }

        uint256 n = handler.blockCount();
        for (uint256 i; i < n; i++) {
            uint256 b = handler.blocks(i);
            if (handler.used(b) || handler.forfeited(b)) continue;
            if (b < block.number) hook.settleUnused(key, b);
            else stillHeld += handler.topBid(b);
        }

        if (hook.proceeds(poolId) > 0) hook.distribute(key);
        assertEq(hook.proceeds(poolId), 0, "proceeds donated");
        assertEq(address(hook).balance, stillHeld, "only future bids and router refunds remain");

        vm.revertToState(snapshot);
    }

    function afterInvariant() public view {
        assertGt(handler.bidsPlaced(), 0, "no bid ever stood");
        assertGt(handler.bidsRefused(), 0, "no bid was ever refused");
        assertGt(handler.outbids(), 0, "nobody was ever outbid");
        assertGt(handler.refundsWithdrawn(), 0, "no refund was ever withdrawn");
        assertGt(handler.slotsUsed(), 0, "no winner ever used a slot");
        assertGt(handler.blockedSwaps(), 0, "no swap was ever held back for a winner");
        assertGt(handler.ordinarySwaps(), 0, "no ordinary swap filled");
        assertGt(handler.settled(), 0, "no unused bid was ever forfeited");
        assertGt(handler.donations(), 0, "no proceeds were ever donated");
    }
}
