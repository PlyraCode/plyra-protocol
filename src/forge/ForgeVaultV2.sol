// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {Hashes} from "@openzeppelin/contracts/utils/cryptography/Hashes.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {WaterfallDistributor} from "../libraries/WaterfallDistributor.sol";
import {IPortfolioSealLike} from "./interfaces/IPortfolioSealLike.sol";

/// @title ForgeVaultV2
/// @notice A three-tranche credit pool whose loans are a sealed portfolio. Settles in a 6-decimal USD stablecoin.
///
/// @dev    THE TAPE. Right after creating a pool the factory proves every loan against the tenant's sealed book
///         for `sealDay` (PortfolioSeal.verifyLoan), and the pool stores `tapeRoot`: an OpenZeppelin SimpleMerkleTree
///         root over those book leaf hashes, sorted and unique, and `tapeKey`: a sum over the loans' salts.
///         A loan keeps its salt for life, so `tapeKey` names the same loans on any day. Only hashes go
///         onchain; the borrower rows stay with whoever holds the pool bundle.
///
///         PERFORMANCE REPORTS. Each period the tenant's seal publisher signs (EIP-712, this vault is the
///         verifying contract) this pool's own figures for the period, in asset units, with no scaling:
///         scheduled, interest, principal, delinquent, defaulted, recovered. A report is accepted only
///         before `validUntil`, when (1) the signer is `publisherOf(tenant)` on the seal contract, (2) it
///         carries exactly `loanCount` loans, each proven against the bookRoot sealed for `asOfDay`, which
///         the tenant's institution has co-signed if the tenant has one, (3) those leaves, sorted, hash to
///         the signed `loansRoot`, and (4) their salts match `tapeKey`. Per-loan figures cannot be checked
///         onchain without putting borrower rows onchain, so anyone holding the bundle recomputes
///         delinquent and defaulted from the sealed records. The seal a pool reads is on the pool's own
///         chain; see TRUST.md, also for what a pool's calldata makes public.
///
///         MONEY. Investors deposit into a tranche while the pool is Open. The originator draws capital to
///         fund the loans, never more than the most junior coverage allows. The submitter pays in what a
///         report says came in. Principal moves deployed capital back to cash. Interest, and any recovery
///         above unrestored write-downs, pays the protocol fee, then each tranche's coupon and arrears,
///         senior first; a coupon accrues only on capital lent out, and unpaid coupons carry forward without
///         interest. What is left restores write-downs, senior first, and only then pays equity. A recovery
///         first cancels loss reported and not yet written down, then restores write-downs, and only the
///         rest is income. Yield never comes from the raw balance, so a donation is never distributed.
///
///         LOSSES. Reported losses gather until they reach MIN_LOSS_BPS of deployed capital, then wait
///         `lossTimelock` behind a guardian veto, during which withdrawals and capital returns freeze and
///         equity's cash is held back; `realizeLoss` then writes NAV down equity first and reduces deployed
///         capital, and whatever gathered meanwhile freezes the pool at once if it is due. A loss that leaves
///         equity's NAV under half its allocation of the capital out makes the pool Defaulted. In Defaulted, a
///         junior tranche can withdraw only idle cash above the NAV of the tranches over it. Otherwise
///         withdrawals redeem shares pro-rata to tranche NAV, from idle cash, never below a tranche's share
///         of deployed capital, and a junior tranche also stays behind delinquent exposure and gathered
///         losses that it would absorb. A share redeems at NAV less its tranche's share of the gathered loss,
///         and between two changes to the pool's cash or capital each holder takes the same fraction of their
///         shares. A report realizes a loss past its timelock first.
///
///         Accounting invariant: trancheNav[0] + trancheNav[1] + trancheNav[2] == idleCash + deployed, and
///         asset.balanceOf(this) >= idleCash + yieldReserved + feesAccrued + residualHeld.
contract ForgeVaultV2 is ReentrancyGuard, EIP712 {
    using SafeERC20 for IERC20;

    // --- Types ---

    enum Status {
        Open, // taking deposits, nothing deployed yet
        Active, // capital deployed, reports flowing
        Impaired, // a loss is waiting out the timelock; withdrawals frozen
        Defaulted, // a realized loss left the first-loss (equity) tranche under half its allocation of the capital out
        Matured // capital returned and the pool closed

    }

    struct LoanProof {
        bytes32 salt;
        bytes32 recordHash;
        bytes32[] proof;
    }

    struct PerformanceReport {
        uint32 period; // 1, 2, 3, ... no gaps
        uint32 asOfDay; // YYYYMMDD of the seal the loans are proven against
        uint16 periodDays; // length of the period, for coupon accrual; at most the days since lastCountedDay
        uint32 loanCount; // must equal the pool's loanCount
        uint64 validUntil; // the report cannot be submitted after this time
        bytes32 loansRoot; // SimpleMerkleTree root over the pool's day-asOfDay book leaves
        uint256 scheduled; // due in the period; signed for the record, not used onchain
        uint256 interest; // interest collected in the period
        uint256 principal; // principal repaid in the period
        uint256 delinquent; // exposure past due at asOfDay
        uint256 defaulted; // exposure that defaulted in the period
        uint256 recovered; // recovered in the period
    }

    struct Config {
        address factory;
        address originator;
        address guardian;
        address treasury;
        address asset;
        address seal;
        bytes32 tenant;
        uint32 sealDay;
        uint256 capacity;
        uint16[3] allocationBps;
        uint32[3] aprBps;
        uint64 lossTimelock;
        uint16 protocolFeeBps;
    }

    struct PendingLoss {
        uint32 period;
        uint256 amount;
        uint64 executeAfter;
    }

    // --- Constants ---

    uint8 private constant NUM_TRANCHES = 3;
    uint8 private constant SENIOR = 0;
    uint8 private constant MEZZANINE = 1;
    uint8 private constant EQUITY = 2;
    uint256 private constant BPS = 10_000;
    uint256 private constant MAX_LOANS = 180; // from a book of up to 92,160 loans this fits 15M gas and a 128 KB transaction
    uint256 public constant MIN_LOSS_BPS = 10; // a smaller gathered loss does not freeze the pool
    uint256 private constant WAD = 1e18;

    bytes32 private constant REPORT_TYPEHASH = keccak256(
        "PerformanceReport(uint32 period,uint32 asOfDay,uint16 periodDays,uint32 loanCount,uint64 validUntil,"
        "bytes32 loansRoot,uint256 scheduled,uint256 interest,uint256 principal,uint256 delinquent,"
        "uint256 defaulted,uint256 recovered)"
    );

    // --- Immutables ---

    address public immutable factory;
    address public immutable originator;
    address public immutable guardian;
    address public immutable treasury;
    IERC20 public immutable asset;
    IPortfolioSealLike public immutable portfolioSeal;
    bytes32 public immutable tenant;
    uint32 public immutable sealDay;
    uint256 public immutable capacity;
    uint64 public immutable lossTimelock;
    uint16 public immutable protocolFeeBps;

    // --- Pool terms ---

    uint256[3] public allocationBps;
    uint256[3] public aprBps;
    bytes32 public tapeRoot;
    bytes32 public tapeKey;
    uint32 public loanCount;

    // --- State ---

    Status public status;
    Status private _statusBeforeImpaired;

    uint256[3] public trancheNav;
    uint256[3] public totalShares;
    mapping(uint8 tranche => mapping(address user => uint256 shares)) private _shares;

    uint256 public idleCash;
    uint256 public deployed;

    uint256[3] public yieldPerShare; // WAD-scaled
    mapping(uint8 tranche => mapping(address user => uint256 checkpoint)) private _yieldCheckpoint;
    mapping(uint8 tranche => mapping(address user => uint256 amount)) private _pendingYield;
    uint256 public yieldReserved; // credited and not yet claimed
    uint256[3] public yieldUnsettled; // credited to a tranche and not yet settled to a holder

    uint32 public lastPeriod;
    uint32 public lastReportDay;
    uint32 public lastCountedDay; // coupons are counted through this day (days since January 1, 1970); see drawdown
    uint256 public totalDistributed;
    uint256 public totalLossRealized;
    uint256 public totalRestored;

    PendingLoss public pendingLoss;
    uint256 public gatheredLoss; // reported and not yet realized or vetoed, the pending loss included
    uint256 public lastDelinquent; // from the latest report
    uint256[3] public couponArrears; // coupons owed and unpaid
    uint256 public peakDeployed; // the most out since the last report, which coupons accrue on
    uint256[3] public writtenDown; // write-downs not yet restored
    uint256 public residualHeld; // equity's cash, held while a loss is pending, and any it could not be credited
    uint256 public feesAccrued; // owed to the treasury
    mapping(bytes32 digest => bool) private _reportCancelled;
    uint256 public lossId; // numbers each queued loss, so a veto names the one the guardian reviewed
    uint256[3] private _lossSinceReport; // written down since the last report and not restored, still lent for its coupon

    /// @dev The originator's draws and returns on one day: their sum, and the highest that sum reached during the day.
    struct DayMoves {
        int256 net;
        uint256 rise;
    }

    mapping(uint256 day => DayMoves) private _moves;

    /// @dev Between two changes to the pool's cash or capital, each holder can take the same fraction of their shares.
    struct ExitWindow {
        uint64 epoch;
        uint192 fraction; // WAD
    }

    struct Exited {
        uint64 epoch;
        uint192 shares;
    }

    uint64 private _epoch; // moves on every change to the pool's cash, capital or status other than a withdrawal
    ExitWindow[3] private _window;
    mapping(uint8 tranche => mapping(address user => Exited)) private _exited;

    // --- Events ---

    event Deposited(address indexed investor, uint8 indexed tranche, uint256 amount, uint256 shares);
    event Withdrawn(address indexed investor, uint8 indexed tranche, uint256 shares, uint256 amount);
    event YieldClaimed(address indexed investor, uint8 indexed tranche, uint256 amount);
    event Drawdown(address indexed originator, uint256 amount, uint256 deployed);
    event CapitalReturned(address indexed payer, uint256 amount, uint256 deployed);
    event ReportAccepted(
        uint32 indexed period,
        uint32 asOfDay,
        bytes32 loansRoot,
        uint256 interest,
        uint256 principal,
        uint256 delinquent,
        uint256 defaulted,
        uint256 recovered
    );
    event Distributed(uint32 indexed period, uint256 credited, uint256[3] amounts, uint256 protocolFee);
    event WriteDownRestored(uint256 amount, uint256[3] writtenDown);
    event ReportCancelled(bytes32 indexed digest);
    event FeesCollected(uint256 amount);
    event LossQueued(uint256 indexed id, uint32 indexed period, uint256 amount, uint64 executeAfter);
    event LossRealized(uint32 indexed period, uint256 amount, uint256[3] losses);
    event LossVetoed(uint32 indexed period, uint256 amount);
    event StatusChanged(Status from, Status to);

    // --- Errors ---

    error BadTranche(uint8 tranche);
    error BadLoanCount(uint256 count);
    error LoanNotSealed(uint256 index);
    error LoansNotAscending(uint256 index);
    error WrongStatus(Status status);
    error ZeroAmount();
    error OverCapacity(uint8 tranche, uint256 room);
    error NotOriginator();
    error NotGuardian();
    error OverDrawable(uint256 drawable);
    error OverDeployed(uint256 deployed);
    error InsufficientShares(uint256 held);
    error OverWithdrawable(uint256 withdrawable);
    error BadPeriod(uint32 expected);
    error BadDay(uint32 lastDay);
    error BadPeriodDays(uint16 days_);
    error LoanCountMismatch(uint32 expected);
    error BadSigner(address recovered);
    error LoansRootMismatch(bytes32 computed);
    error NoPendingLoss();
    error LossTimelocked(uint64 executeAfter);
    error VetoExpired(uint64 executeAfter);
    error ReportExpired(uint64 validUntil);
    error ReportIsCancelled();
    error FutureDay(uint32 day);
    error NotPublisher();
    error SealNotConfirmed(uint32 day);
    error NotTapeLoans(bytes32 computed);
    error TokenTookAFee(uint256 received);
    error CapitalOutstanding(uint256 deployed);
    error WriteDownsOutstanding();
    error CouponsOwed();
    error TapeNotBindable();
    error StaleVeto(uint256 pending);
    error LastShareCarriesLoss();

    modifier onlyOriginator() {
        if (msg.sender != originator) revert NotOriginator();
        _;
    }

    // --- Construction. ForgeFactoryV2 checks the terms first, then binds the sealed tape. ---

    constructor(Config memory c) EIP712("Plyra Pool", "3") {
        // slither-disable-next-line timestamp
        if (_dayNumber(c.sealDay) > block.timestamp / 1 days + 1) revert FutureDay(c.sealDay);
        factory = c.factory;
        originator = c.originator;
        guardian = c.guardian;
        treasury = c.treasury;
        asset = IERC20(c.asset);
        portfolioSeal = IPortfolioSealLike(c.seal);
        tenant = c.tenant;
        sealDay = c.sealDay;
        capacity = c.capacity;
        lossTimelock = c.lossTimelock;
        protocolFeeBps = c.protocolFeeBps;
        for (uint256 i = 0; i < NUM_TRANCHES; ++i) {
            allocationBps[i] = c.allocationBps[i];
            aprBps[i] = c.aprBps[i];
        }
        lastReportDay = c.sealDay;
        lastCountedDay = uint32(_dayNumber(c.sealDay));
        status = Status.Open;
    }

    /// @notice The factory's one call, in the transaction that creates the pool. The proofs come here and not through
    ///         the constructor because constructor arguments count against the 49,152-byte initcode limit.
    function bindTape(LoanProof[] memory loans) external {
        if (msg.sender != factory || loanCount != 0) revert TapeNotBindable();
        (tapeRoot, tapeKey) = _provenRoot(sealDay, loans);
        loanCount = uint32(loans.length);
    }

    // --- Investors ---

    /// @notice Deposit into a tranche while the pool is Open. Shares are priced at tranche NAV.
    function deposit(uint8 tranche, uint256 amount) external nonReentrant returns (uint256 shares) {
        _checkTranche(tranche);
        if (status != Status.Open) revert WrongStatus(status);
        if (amount == 0) revert ZeroAmount();
        uint256 cap = capacity * allocationBps[tranche] / BPS;
        uint256 nav = trancheNav[tranche];
        if (nav + amount > cap) revert OverCapacity(tranche, cap > nav ? cap - nav : 0);

        uint256 supply = totalShares[tranche];
        shares = (supply == 0 || nav == 0) ? amount : Math.mulDiv(amount, supply, nav);
        if (shares == 0) revert ZeroAmount();

        // No yield is credited while a pool is Open, so this settles nothing today. It stays so that a holder who
        // deposits after yield was credited could never claim yield from before their deposit.
        _settleYield(tranche, msg.sender);
        _shares[tranche][msg.sender] += shares;
        totalShares[tranche] = supply + shares;
        ++_epoch;
        trancheNav[tranche] = nav + amount;
        idleCash += amount;

        _pull(amount);
        emit Deposited(msg.sender, tranche, amount, shares);
    }

    /// @notice Redeem shares at tranche NAV, less the tranche's share of any loss gathered and not yet written down,
    ///         which stays in the tranche to absorb it. Until the pool's cash or capital next changes, each holder can
    ///         take the same fraction of their shares, so no one takes the others' share of the idle cash. Whoever
    ///         leaves takes their share of the tranche's arrears and unrestored write-downs with them, so they do not
    ///         pass to the holders who stay. The last share out also takes the tranche's yield that per-share rounding
    ///         left unclaimed. A share worth nothing can still leave, for nothing, unless it is the tranche's last share and the
    ///         tranche carries part of a gathered loss. Frozen while a loss waits out its
    ///         timelock.
    function withdraw(uint8 tranche, uint256 shares) external nonReentrant returns (uint256 amount) {
        _checkTranche(tranche);
        if (status == Status.Impaired) revert WrongStatus(status);
        if (shares == 0) revert ZeroAmount();
        uint256 held = _shares[tranche][msg.sender];
        if (shares > held) revert InsufficientShares(held);

        amount = previewWithdraw(tranche, shares);
        // What a leaver pays toward a gathered loss stays with the holders who carry it, so the last share cannot leave
        // it in a tranche with no shares, where a veto or recovery would hand it to no one.
        if (shares == totalShares[tranche] && _exitNav(tranche) < trancheNav[tranche]) revert LastShareCarriesLoss();
        uint256 limit = withdrawable(tranche);
        if (amount > limit) revert OverWithdrawable(limit);
        (uint256 fraction, uint256 done) = _exitWindow(tranche, msg.sender);
        if (_window[tranche].epoch != _epoch) _window[tranche] = ExitWindow(_epoch, uint192(fraction));
        uint256 allowed = _allowed(held, done, fraction);
        if (shares > allowed) revert OverWithdrawable(previewWithdraw(tranche, allowed));
        _exited[tranche][msg.sender] = Exited(_epoch, uint192(done + shares));

        _settleYield(tranche, msg.sender);
        _shares[tranche][msg.sender] = held - shares;
        uint256 supply = totalShares[tranche];
        // Equity has no coupon, so it is never owed arrears.
        if (tranche != EQUITY) couponArrears[tranche] -= Math.mulDiv(couponArrears[tranche], shares, supply);
        writtenDown[tranche] -= Math.mulDiv(writtenDown[tranche], shares, supply);
        totalShares[tranche] = supply - shares;
        if (supply == shares) {
            _pendingYield[tranche][msg.sender] += yieldUnsettled[tranche];
            yieldUnsettled[tranche] = 0;
        }
        trancheNav[tranche] -= amount;
        idleCash -= amount;

        if (amount != 0) asset.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, tranche, shares, amount);
    }

    /// @notice Claim yield credited to the caller's shares by accepted reports.
    function claimYield(uint8 tranche) external nonReentrant returns (uint256 claimed) {
        _checkTranche(tranche);
        _settleYield(tranche, msg.sender);
        claimed = _pendingYield[tranche][msg.sender];
        if (claimed == 0) return 0;
        _pendingYield[tranche][msg.sender] = 0;
        yieldReserved -= claimed;
        asset.safeTransfer(msg.sender, claimed);
        emit YieldClaimed(msg.sender, tranche, claimed);
    }

    // --- Originator ---

    /// @notice Draw capital to fund the sealed loans. Deployed capital never exceeds what every tranche
    ///         covers at its allocation, so subordination holds on every deployed dollar.
    function drawdown(uint256 amount) external nonReentrant onlyOriginator {
        if (status != Status.Open && status != Status.Active) revert WrongStatus(status);
        if (amount == 0) revert ZeroAmount();
        uint256 limit = drawable();
        if (amount > limit) revert OverDrawable(limit);
        deployed += amount;
        idleCash -= amount;
        peakDeployed = Math.max(peakDeployed, deployed);
        _move(int256(amount));
        if (status == Status.Open) {
            // The first period counts from the day capital first goes out, never before the seal day, so the days a
            // pool sat Open earn no coupon.
            lastCountedDay = uint32(Math.max(lastCountedDay, block.timestamp / 1 days - 1));
            _setStatus(Status.Active);
        }
        asset.safeTransfer(originator, amount);
        emit Drawdown(originator, amount, deployed);
    }

    /// @notice Return deployed capital (principal) to the pool. Frozen while a loss is pending, and never past
    ///         the capital a reported loss already claims. Originator only, so no one else can move the figure
    ///         a signed report's principal has to fit.
    function returnCapital(uint256 amount) external nonReentrant onlyOriginator {
        if (status == Status.Impaired) revert WrongStatus(status);
        if (amount == 0) revert ZeroAmount();
        if (amount + gatheredLoss > deployed) revert OverDeployed(deployed);
        deployed -= amount;
        idleCash += amount;
        _move(-int256(amount));
        _pull(amount);
        emit CapitalReturned(msg.sender, amount, deployed);
    }

    /// @notice Close the pool once all capital is back, no loss is pending or unrestored, no coupon is owed and the
    ///         period capital was last out has been reported. Closing ends reports, so a pool short of any of these
    ///         stays open until it is paid or its holders have left.
    function close() external onlyOriginator {
        if (status == Status.Impaired || status == Status.Matured) revert WrongStatus(status);
        if (deployed != 0) revert CapitalOutstanding(deployed);
        if (writtenDown[0] + writtenDown[1] + writtenDown[2] != 0) revert WriteDownsOutstanding();
        if (couponArrears[0] + couponArrears[1] != 0) revert CouponsOwed(); // equity has no coupon
        if (peakDeployed != 0 && totalNav() != 0) revert CouponsOwed();
        _setStatus(Status.Matured);
    }

    // --- Performance reports ---

    /// @notice Submit a signed, sealed performance report. The caller pays in what the report says came in.
    /// @param r       The figures, signed by the tenant's seal publisher.
    /// @param loans   One proof per pool loan against the seal for r.asOfDay, leaves strictly ascending.
    /// @param signature EIP-712 signature over r by publisherOf(tenant).
    function submitReport(PerformanceReport calldata r, LoanProof[] memory loans, bytes calldata signature)
        external
        nonReentrant
    {
        uint256 dayNumber = _checkReport(r, loans, signature);
        // A loss past its timelock is written down before the report, so whoever calls first cannot choose the outcome.
        // slither-disable-next-line timestamp
        if (pendingLoss.amount != 0 && block.timestamp >= pendingLoss.executeAfter) _realizeLoss();
        ++_epoch;

        lastPeriod = r.period;
        lastReportDay = r.asOfDay;
        lastCountedDay = uint32(dayNumber);
        lastDelinquent = r.delinquent;
        emit ReportAccepted(
            r.period, r.asOfDay, r.loansRoot, r.interest, r.principal, r.delinquent, r.defaulted, r.recovered
        );

        // A loss cannot claim capital that is not out, so returning capital first cannot shrink it.
        if (r.principal + r.defaulted + gatheredLoss > deployed) revert OverDeployed(deployed);
        deployed -= r.principal;
        idleCash += r.principal;
        gatheredLoss += r.defaulted;
        bool wasPending = pendingLoss.amount != 0;
        uint256 cancelled = _cancelReportedLoss(r.recovered);
        _queueIfDue(r.period);

        uint256 restored = _restore(r.recovered - cancelled);
        uint256 paidIn = r.principal + cancelled + restored
            + _distribute(r.period, r.interest + r.recovered - cancelled - restored, r.periodDays);
        // A pending loss this report's cash ended releases equity's held cash only now, so it pays this report's
        // coupons first.
        if (wasPending && pendingLoss.amount == 0) _afterPendingLoss(r.period);
        peakDeployed = _peakSince(dayNumber);
        delete _lossSinceReport;
        _liftDefault();
        if (paidIn != 0) _pull(paidIn);
    }

    /// @notice The publisher withdraws a report it signed and no one has submitted.
    function cancelReport(bytes32 digest) external {
        if (msg.sender != portfolioSeal.publisherOf(tenant)) revert NotPublisher();
        _reportCancelled[digest] = true;
        emit ReportCancelled(digest);
    }

    /// @notice Send accrued protocol fees to the treasury. Separate from reports, so a treasury the token
    ///         refuses to pay cannot stop one.
    function collectFees() external nonReentrant {
        uint256 amount = feesAccrued;
        if (amount == 0) revert ZeroAmount();
        feesAccrued = 0;
        asset.safeTransfer(treasury, amount);
        emit FeesCollected(amount);
    }

    /// @notice Write the pending loss down the tranches, equity first, once the timelock has passed.
    // slither-disable-start incorrect-equality,timestamp
    // A zero pending amount is the "no loss queued" sentinel (_queueLoss never stores zero). The timelock is
    // a delay measured in minutes to days, far above the few seconds a validator can skew a timestamp.
    function realizeLoss() external nonReentrant {
        PendingLoss memory p = pendingLoss;
        if (p.amount == 0) revert NoPendingLoss();
        if (block.timestamp < p.executeAfter) revert LossTimelocked(p.executeAfter);
        _realizeLoss();
    }

    /// @dev A report realizes a loss past its timelock before anything else, the same as realizeLoss before it.
    function _realizeLoss() private {
        PendingLoss memory p = pendingLoss;
        delete pendingLoss;
        ++_epoch;

        uint256[3] memory navs = [trancheNav[0], trancheNav[1], trancheNav[2]];
        WaterfallDistributor.LossResult memory res = WaterfallDistributor.allocateLoss(p.amount, navs);
        for (uint256 i = 0; i < NUM_TRANCHES; ++i) {
            trancheNav[i] = navs[i] - res.losses[i];
            writtenDown[i] += res.losses[i];
            _lossSinceReport[i] += res.losses[i];
        }
        deployed -= res.totalAbsorbed;
        gatheredLoss -= p.amount;
        totalLossRealized += res.totalAbsorbed;

        // Equity under half its allocation of the capital out is too thin a first loss for the pool to stay Active.
        bool thin =
            trancheNav[EQUITY] == 0 || trancheNav[EQUITY] < Math.mulDiv(deployed, allocationBps[EQUITY], 2 * BPS);
        Status next = (thin || _statusBeforeImpaired == Status.Defaulted) ? Status.Defaulted : _statusBeforeImpaired;
        _setStatus(next);
        emit LossRealized(p.period, res.totalAbsorbed, res.losses);
        _afterPendingLoss(p.period);
    }

    /// @notice Guardian veto of a pending loss (a false or mistaken report), only before its timelock ends.
    ///         After that anyone can realize it. The figures stay on record.
    /// @param id The loss the guardian reviewed, from LossQueued, so a veto never lands on one queued after it.
    function vetoLoss(uint256 id) external {
        if (msg.sender != guardian) revert NotGuardian();
        PendingLoss memory p = pendingLoss;
        if (p.amount == 0) revert NoPendingLoss();
        if (id != lossId) revert StaleVeto(lossId);
        if (block.timestamp >= p.executeAfter) revert VetoExpired(p.executeAfter);
        delete pendingLoss;
        ++_epoch;
        gatheredLoss -= p.amount;
        _setStatus(_statusBeforeImpaired);
        emit LossVetoed(p.period, p.amount);
        _afterPendingLoss(p.period);
    }
    // slither-disable-end incorrect-equality,timestamp

    // --- Views ---

    function reportDigest(PerformanceReport calldata r) public view returns (bytes32) {
        return _hashTypedDataV4(
            keccak256(
                abi.encode(
                    REPORT_TYPEHASH,
                    r.period,
                    r.asOfDay,
                    r.periodDays,
                    r.loanCount,
                    r.validUntil,
                    r.loansRoot,
                    r.scheduled,
                    r.interest,
                    r.principal,
                    r.delinquent,
                    r.defaulted,
                    r.recovered
                )
            )
        );
    }

    function totalNav() public view returns (uint256) {
        return trancheNav[0] + trancheNav[1] + trancheNav[2];
    }

    function sharesOf(uint8 tranche, address user) external view returns (uint256) {
        return _shares[tranche][user];
    }

    function claimableYield(uint8 tranche, address user) external view returns (uint256) {
        return _pendingYield[tranche][user] + _accrued(tranche, user);
    }

    /// @return What `shares` redeem for at the tranche's NAV less its share of the gathered loss (rounded down).
    function previewWithdraw(uint8 tranche, uint256 shares) public view returns (uint256) {
        uint256 supply = totalShares[tranche];
        if (supply == 0) return 0;
        return Math.mulDiv(shares, _exitNav(tranche), supply);
    }

    /// @return The most a tranche can take out now: idle cash, above its share of deployed capital and of any
    ///         delinquent exposure or gathered loss it would absorb. In Defaulted, what is above the tranches over it.
    function withdrawable(uint8 tranche) public view returns (uint256) {
        if (status == Status.Impaired) return 0;
        uint256 nav = trancheNav[tranche];
        if (status == Status.Defaulted) {
            uint256 ahead;
            for (uint256 i = 0; i < tranche; ++i) {
                ahead += trancheNav[i];
            }
            return idleCash > ahead ? Math.min(idleCash - ahead, nav) : 0;
        }
        // Capital out sits on each tranche by allocation, junior first, and what a short tranche cannot cover falls on the
        // tranches over it, then under it, the same way coupons count it. Locking only the allocation would let the
        // tranches together release more than the idle cash, and one holder's exit take another's window.
        uint256 locked = Math.max(
            _lentBy(tranche), Math.mulDiv(deployed, allocationBps[tranche], BPS, Math.Rounding.Ceil)
        );
        if (tranche != SENIOR) {
            uint256 atRisk = Math.min(lastDelinquent + gatheredLoss, deployed);
            for (uint256 i = EQUITY; i > tranche; --i) {
                atRisk -= Math.min(atRisk, trancheNav[i]);
            }
            locked = Math.max(locked, atRisk);
        }
        return Math.min(idleCash, nav - Math.min(nav, locked));
    }

    function maxWithdrawShares(uint8 tranche, address user) external view returns (uint256) {
        if (status == Status.Impaired) return 0;
        uint256 held = _shares[tranche][user];
        (uint256 fraction, uint256 done) = _exitWindow(tranche, user);
        uint256 allowed = _allowed(held, done, fraction);
        uint256 nav = _exitNav(tranche);
        uint256 max = nav == 0 ? allowed : Math.min(allowed, Math.mulDiv(withdrawable(tranche), totalShares[tranche], nav));
        // The last share stays while the tranche carries part of a gathered loss.
        if (max != 0 && max == totalShares[tranche] && nav < trancheNav[tranche]) return max - 1;
        return max;
    }

    /// @return How much more the originator can deploy: every tranche must cover its allocation of it. With a
    ///         delinquency on record, capital that came back since the last report waits for the next one, or
    ///         returning and redrawing it would let junior capital out from behind the delinquent loans. Nothing
    ///         goes out while more is past due or claimed by a loss than is out, whichever side of a report it came back.
    function drawable() public view returns (uint256) {
        if (status != Status.Open && status != Status.Active) return 0;
        if (lastDelinquent != 0 && deployed < peakDeployed) return 0;
        if (lastDelinquent + gatheredLoss > deployed) return 0;
        uint256 limit = type(uint256).max;
        for (uint256 i = 0; i < NUM_TRANCHES; ++i) {
            limit = Math.min(limit, Math.mulDiv(trancheNav[i], BPS, allocationBps[i]));
        }
        if (limit <= deployed) return 0;
        return Math.min(limit - deployed, idleCash);
    }

    // --- Internal ---

    /// @return dayNumber The report's day, in days since January 1, 1970.
    function _checkReport(PerformanceReport calldata r, LoanProof[] memory loans, bytes calldata signature)
        private
        view
        returns (uint256 dayNumber)
    {
        if (status != Status.Active && status != Status.Impaired && status != Status.Defaulted) {
            revert WrongStatus(status);
        }
        // slither-disable-next-line timestamp
        if (block.timestamp > r.validUntil) revert ReportExpired(r.validUntil);
        if (r.period != lastPeriod + 1) revert BadPeriod(lastPeriod + 1);
        if (r.asOfDay <= lastReportDay) revert BadDay(lastReportDay);
        dayNumber = _dayNumber(r.asOfDay);
        // slither-disable-next-line timestamp
        if (dayNumber > block.timestamp / 1 days + 1) revert FutureDay(r.asOfDay);
        // A first report on a day before capital went out has no day of lending to count.
        if (r.periodDays == 0 || dayNumber <= lastCountedDay || r.periodDays > dayNumber - lastCountedDay) {
            revert BadPeriodDays(r.periodDays);
        }
        if (r.loanCount != loanCount || loans.length != loanCount) revert LoanCountMismatch(loanCount);

        bytes32 digest = reportDigest(r);
        if (_reportCancelled[digest]) revert ReportIsCancelled();
        address signer = ECDSA.recover(digest, signature);
        if (signer == address(0) || signer != portfolioSeal.publisherOf(tenant)) revert BadSigner(signer);

        (bytes32 root, bytes32 key) = _provenRoot(r.asOfDay, loans);
        if (root != r.loansRoot) revert LoansRootMismatch(root);
        if (key != tapeKey) revert NotTapeLoans(key);
    }

    function _checkTranche(uint8 tranche) private pure {
        if (tranche >= NUM_TRANCHES) revert BadTranche(tranche);
    }

    function _bookLeaf(uint32 day, bytes32 salt, bytes32 recordHash) private view returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(tenant, day, salt, recordHash))));
    }

    /// @dev Proves every loan in the book sealed for (tenant, day) and returns the SimpleMerkleTree root over
    ///      their leaves and the sum over their salts, which names the set whatever order the leaves fall in.
    ///      Leaves must be strictly ascending, which also makes them unique. A tenant with an institution
    ///      counts only a co-signed seal; a co-signature stands after the institution's key rotates.
    function _provenRoot(uint32 day, LoanProof[] memory loans) private view returns (bytes32, bytes32) {
        uint256 n = loans.length;
        if (n == 0 || n > MAX_LOANS) revert BadLoanCount(n);
        if (portfolioSeal.institutionOf(tenant) != address(0) && portfolioSeal.seal(tenant, day).confirmedBy == address(0)) {
            revert SealNotConfirmed(day);
        }
        bytes32[] memory leaves = new bytes32[](n);
        uint256 key;
        for (uint256 i = 0; i < n; ++i) {
            LoanProof memory l = loans[i];
            // Bounded by MAX_LOANS; a view (staticcall) into an owner-approved seal, reverting on failure.
            // slither-disable-next-line calls-loop
            if (!portfolioSeal.verifyLoan(tenant, day, l.salt, l.recordHash, l.proof)) revert LoanNotSealed(i);
            leaves[i] = _bookLeaf(day, l.salt, l.recordHash);
            if (i != 0 && leaves[i] <= leaves[i - 1]) revert LoansNotAscending(i);
            unchecked {
                key += uint256(keccak256(abi.encode(l.salt)));
            }
        }
        return (_simpleRoot(leaves), bytes32(key));
    }

    /// @dev Days since the civil epoch for a YYYYMMDD day (Howard Hinnant's days_from_civil).
    function _dayNumber(uint32 day) private pure returns (uint256) {
        uint256 y = day / 10_000;
        uint256 m = (day / 100) % 100;
        uint256 d = day % 100;
        if (m <= 2) y -= 1;
        uint256 era = y / 400;
        uint256 yearOfEra = y - era * 400;
        uint256 dayOfYear = (153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + d - 1;
        return era * 146_097 + yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear - 719_468;
    }

    /// @dev OpenZeppelin SimpleMerkleTree root over leaves already sorted ascending: leaves fill the tail of
    ///      a (2n - 1) array in order from the end, each internal node i = commutativeKeccak(2i + 1, 2i + 2).
    function _simpleRoot(bytes32[] memory leaves) internal pure returns (bytes32) {
        uint256 n = leaves.length;
        bytes32[] memory tree = new bytes32[](2 * n - 1);
        for (uint256 i = 0; i < n; ++i) {
            tree[tree.length - 1 - i] = leaves[i];
        }
        for (uint256 i = n - 1; i > 0; --i) {
            uint256 node = i - 1;
            tree[node] = Hashes.commutativeKeccak256(tree[2 * node + 1], tree[2 * node + 2]);
        }
        return tree[0];
    }

    /// @return paidIn What the report's payer owes for this income; what no tranche can take is not pulled.
    function _distribute(uint32 period, uint256 amount, uint16 periodDays) private returns (uint256 paidIn) {
        WaterfallDistributor.TrancheState[3] memory states = [
            WaterfallDistributor.TrancheState(0, 0, 0),
            WaterfallDistributor.TrancheState(0, 0, 0),
            WaterfallDistributor.TrancheState(0, 0, 0)
        ];
        // A coupon accrues on capital lent out. What a tranche's NAV no longer covers falls first to the tranches
        // over it, then to any under it, so the capital out is always someone's.
        uint256[3] memory base;
        uint256 lent = peakDeployed;
        uint256 bpsLeft = BPS;
        // Capital written down since the last report was lent for this period, so its tranche still covers it.
        uint256[3] memory cover;
        for (uint256 i = NUM_TRANCHES; i > 0; --i) {
            uint256 t = i - 1;
            cover[t] = trancheNav[t] + _lossSinceReport[t];
            base[t] = Math.min(cover[t], Math.mulDiv(lent, allocationBps[t], bpsLeft));
            lent -= base[t];
            bpsLeft -= allocationBps[t];
        }
        for (uint256 t = 0; t < NUM_TRANCHES; ++t) {
            uint256 more = Math.min(lent, cover[t] - base[t]);
            lent -= more;
            states[t] = WaterfallDistributor.TrancheState({
                targetApr: aprBps[t],
                totalShares: totalShares[t],
                depositValue: base[t] + more
            });
        }
        uint256 fee = Math.mulDiv(amount, protocolFeeBps, BPS);
        uint256 periodBps = Math.max(1, uint256(periodDays) * BPS / 365);
        WaterfallDistributor.DistributionResult memory res =
            WaterfallDistributor.distributeYield(amount - fee, states, periodBps, couponArrears);
        couponArrears = res.unpaid;

        uint256[3] memory credited = [_creditYield(SENIOR, res.amounts[0]), _creditYield(MEZZANINE, res.amounts[1]), 0];
        // Equity's share restores write-downs first, and waits while a loss is pending. With no equity to pay, it
        // repays loss reported and not yet written down, and what is left is not pulled.
        uint256 restored = _restore(res.amounts[2]);
        uint256 residual = res.amounts[2] - restored;
        if (totalShares[EQUITY] == 0) {
            paidIn = _cancelReportedLoss(residual);
            // The fee is a share of what the pool collects, not of income that stays with the submitter.
            fee = Math.min(
                fee, Math.mulDiv(restored + credited[0] + credited[1] + paidIn, protocolFeeBps, BPS - protocolFeeBps)
            );
        } else if (pendingLoss.amount != 0) {
            residualHeld += residual;
            paidIn = residual;
        } else {
            paidIn = _rebuildEquity(residual);
            credited[2] = _creditYield(EQUITY, residual - paidIn);
        }
        uint256 total = credited[0] + credited[1] + credited[2];
        paidIn += restored + total + fee;
        if (paidIn == 0) return 0;

        feesAccrued += fee;
        emit Distributed(period, total, credited, fee);
    }

    /// @dev Write NAV back, senior first, up to `amount`, and move it to cash. A tranche with no holders has
    ///      no one to restore. Whether this lifts a default is decided after the report's or the loss's last change.
    ///      NAV written back from a loss since the last report leaves that loss's coupon cover, so it counts once.
    function _restore(uint256 amount) private returns (uint256 used) {
        for (uint256 i = 0; i < NUM_TRANCHES; ++i) {
            uint256 cure = totalShares[i] == 0 ? 0 : Math.min(amount - used, writtenDown[i]);
            writtenDown[i] -= cure;
            trancheNav[i] += cure;
            _lossSinceReport[i] -= Math.min(cure, _lossSinceReport[i]);
            used += cure;
        }
        if (used == 0) return 0;
        idleCash += used;
        totalRestored += used;
        emit WriteDownRestored(used, writtenDown);
    }

    /// @dev Credit yield to a tranche's holders. Without holders, or below per-share precision, nothing is credited.
    ///      What the index and each holder's share of it round down stays in yieldUnsettled until the tranche's last
    ///      share leaves, and goes to that holder.
    function _creditYield(uint8 tranche, uint256 amount) private returns (uint256) {
        uint256 delta = WaterfallDistributor.calculateYieldPerShareDelta(amount, totalShares[tranche]);
        if (delta == 0) return 0;
        yieldPerShare[tranche] += delta;
        yieldUnsettled[tranche] += amount;
        yieldReserved += amount;
        totalDistributed += amount;
        return amount;
    }

    /// @dev Pull from the caller, refusing a token that delivers less than it was told to.
    function _pull(uint256 amount) private {
        uint256 before = asset.balanceOf(address(this));
        asset.safeTransferFrom(msg.sender, address(this), amount);
        uint256 received = asset.balanceOf(address(this)) - before;
        if (received != amount) revert TokenTookAFee(received);
    }

    /// @dev A pending loss has ended. Equity's held cash pays arrears that built up meanwhile, restores what it can,
    ///      then waits if another loss is due, or rebuilds equity's NAV. The default is decided before a loss that
    ///      is due freezes the pool, and again after the rebuild.
    function _afterPendingLoss(uint32 period) private {
        uint256 held = residualHeld;
        held -= _payArrears(held);
        uint256 rest = held - _restore(held);
        _liftDefault();
        if (_queueIfDue(period)) {
            residualHeld = rest;
        } else {
            uint256 toCredit = rest - _rebuildEquity(rest);
            residualHeld = toCredit - _creditYield(EQUITY, toCredit); // too small to credit, it waits for the next
            _liftDefault();
        }
    }

    /// @dev A Defaulted pool is Active again once every write-down is cleared and mezzanine's and equity's NAV are
    ///      each at their allocation of the capital out, so wiped-out equity leaving, or mezzanine leaving while
    ///      Defaulted, does not lift it. Called at the end of a report or a loss,
    ///      after every restore and rebuild, so a cure that rebuilding completes counts. While a loss is pending, the
    ///      status the pool returns to is lifted instead, so a cure in the report a loss falls due in counts too.
    function _liftDefault() private {
        Status s = status;
        bool pendingFromDefault = s == Status.Impaired && _statusBeforeImpaired == Status.Defaulted;
        if (s != Status.Defaulted && !pendingFromDefault) return;
        if (writtenDown[0] + writtenDown[1] + writtenDown[2] != 0) return;
        if (_shortfall(MEZZANINE) != 0 || _shortfall(EQUITY) != 0) return;
        if (pendingFromDefault) _statusBeforeImpaired = Status.Active;
        else _setStatus(Status.Active);
    }

    function _shortfall(uint8 tranche) private view returns (uint256) {
        uint256 share = Math.mulDiv(deployed, allocationBps[tranche], BPS, Math.Rounding.Ceil);
        return share - Math.min(share, trancheNav[tranche]);
    }

    /// @dev Equity's cash first rebuilds its NAV to its allocation of the capital out. A write-down claim that ended
    ///      when its holder left would otherwise leave those who stay taking cash over a thin cushion.
    function _rebuildEquity(uint256 amount) private returns (uint256 rebuilt) {
        rebuilt = Math.min(amount, _shortfall(EQUITY));
        trancheNav[EQUITY] += rebuilt;
        idleCash += rebuilt;
    }

    function _payArrears(uint256 amount) private returns (uint256 used) {
        for (uint8 t = SENIOR; t < EQUITY; ++t) {
            uint256 paid = _creditYield(t, Math.min(amount - used, couponArrears[t]));
            couponArrears[t] -= paid;
            used += paid;
        }
    }

    /// @dev A recovery first cancels loss reported and not yet written down: that capital is back as cash, and no
    ///      loss remains to write down. What gathered behind a pending loss goes first, then the pending loss.
    ///      submitReport releases equity's held cash for a loss this ends, after the report's coupons.
    function _cancelReportedLoss(uint256 recovery) private returns (uint256 cancelled) {
        cancelled = Math.min(recovery, gatheredLoss);
        if (cancelled == 0) return 0;
        uint256 behind = gatheredLoss - pendingLoss.amount;
        gatheredLoss -= cancelled;
        deployed -= cancelled;
        idleCash += cancelled;
        if (cancelled <= behind) return cancelled;
        pendingLoss.amount -= cancelled - behind;
        if (pendingLoss.amount == 0) {
            delete pendingLoss;
            _setStatus(_statusBeforeImpaired);
        }
    }

    function _queueIfDue(uint32 period) private returns (bool) {
        if (pendingLoss.amount != 0 || gatheredLoss == 0 || gatheredLoss < Math.mulDiv(deployed, MIN_LOSS_BPS, BPS)) {
            return false;
        }
        _queueLoss(period, gatheredLoss);
        return true;
    }

    // slither-disable-next-line timestamp
    function _queueLoss(uint32 period, uint256 amount) private {
        uint64 executeAfter = uint64(block.timestamp) + lossTimelock;
        pendingLoss = PendingLoss({period: period, amount: amount, executeAfter: executeAfter});
        _statusBeforeImpaired = status;
        _setStatus(Status.Impaired);
        emit LossQueued(++lossId, period, amount, executeAfter);
    }

    /// @dev Records the originator's draw (positive) or return (negative) on today's line.
    function _move(int256 amount) private {
        ++_epoch;
        DayMoves storage m = _moves[block.timestamp / 1 days];
        int256 net = m.net + amount;
        m.net = net;
        if (net > 0 && uint256(net) > m.rise) m.rise = uint256(net);
    }

    /// @return peak The most capital out at any time after the report's day, which the next period's coupon accrues on.
    ///         Walks back from today over the originator's draws and returns; what a report moves counts as of its day.
    function _peakSince(uint256 day) private view returns (uint256) {
        int256 running = int256(deployed);
        int256 peak = running;
        for (uint256 d = block.timestamp / 1 days; d > day; --d) {
            DayMoves memory m = _moves[d];
            running -= m.net;
            if (running + int256(m.rise) > peak) peak = running + int256(m.rise);
        }
        return peak > 0 ? uint256(peak) : 0;
    }

    /// @return The capital out that sits on `tranche`: its allocation, junior first, up to its NAV, and then what the
    ///         tranches short of theirs leave, taken by the tranches over them first.
    function _lentBy(uint8 tranche) private view returns (uint256) {
        uint256[3] memory base;
        uint256 lent = deployed;
        uint256 bpsLeft = BPS;
        for (uint256 i = NUM_TRANCHES; i > 0; --i) {
            uint256 t = i - 1;
            base[t] = Math.min(trancheNav[t], Math.mulDiv(lent, allocationBps[t], bpsLeft, Math.Rounding.Ceil));
            lent -= base[t];
            bpsLeft -= allocationBps[t];
        }
        for (uint256 t = 0; t < NUM_TRANCHES; ++t) {
            uint256 more = Math.min(lent, trancheNav[t] - base[t]);
            lent -= more;
            base[t] += more;
        }
        return base[tranche];
    }

    /// @return The tranche's NAV less its junior-first share of the loss gathered and not yet written down.
    function _exitNav(uint8 tranche) private view returns (uint256) {
        uint256 nav = trancheNav[tranche];
        if (gatheredLoss == 0) return nav;
        uint256[3] memory navs = [trancheNav[0], trancheNav[1], trancheNav[2]];
        return nav - WaterfallDistributor.allocateLoss(gatheredLoss, navs).losses[tranche];
    }

    /// @return fraction The share of each holder's shares the tranche can release in this window (WAD).
    /// @return done The shares `user` has already redeemed in it.
    function _exitWindow(uint8 tranche, address user) private view returns (uint256 fraction, uint256 done) {
        ExitWindow memory w = _window[tranche];
        if (w.epoch == _epoch) {
            fraction = w.fraction;
        } else {
            uint256 nav = _exitNav(tranche);
            uint256 supply = totalShares[tranche];
            fraction = nav == 0 || supply == 0
                ? WAD
                : Math.min(WAD, Math.mulDiv(Math.mulDiv(withdrawable(tranche), supply, nav), WAD, supply));
        }
        Exited memory e = _exited[tranche][user];
        if (e.epoch == _epoch) done = e.shares;
    }

    function _allowed(uint256 held, uint256 done, uint256 fraction) private pure returns (uint256) {
        uint256 total = Math.mulDiv(held + done, fraction, WAD);
        return total > done ? Math.min(total - done, held) : 0;
    }

    function _setStatus(Status next) private {
        Status prev = status;
        if (prev == next) return;
        status = next;
        emit StatusChanged(prev, next);
    }

    function _accrued(uint8 tranche, address user) private view returns (uint256) {
        uint256 shares = _shares[tranche][user];
        if (shares == 0) return 0;
        return WaterfallDistributor.calculateUserYield(
            shares, yieldPerShare[tranche], _yieldCheckpoint[tranche][user]
        );
    }

    function _settleYield(uint8 tranche, address user) private {
        uint256 owed = _accrued(tranche, user);
        if (owed != 0) {
            _pendingYield[tranche][user] += owed;
            yieldUnsettled[tranche] -= owed;
        }
        _yieldCheckpoint[tranche][user] = yieldPerShare[tranche];
    }
}
