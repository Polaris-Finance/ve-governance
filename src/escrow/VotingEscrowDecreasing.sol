/// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

// token interfaces
import {
    IERC20Upgradeable as IERC20
} from "@openzeppelin/contracts-upgradeable/token/ERC20/IERC20Upgradeable.sol";
import {
    IERC20MetadataUpgradeable as IERC20Metadata
} from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/IERC20MetadataUpgradeable.sol";
import {ILockDecreasing} from "@lock/ILockDecreasing.sol";

// veGovernance
import {IDAO} from "@aragon/osx-commons-contracts/src/dao/IDAO.sol";
import {IAddressGaugeVoter} from "@voting/IAddressGaugeVoter.sol";
import {
    IEscrowCurveDecreasing as IEscrowCurve
} from "@curve/IEscrowCurveDecreasing.sol";
import {
    IVotingEscrowDecreasing as IVotingEscrow,
    IMerge,
    ISplit,
    IDelegateMoveVoteCaller
} from "@escrow/IVotingEscrowDecreasing.sol";
import {IClockV1_2_0 as IClock} from "@clock/IClock_v1_2_0.sol";

// libraries
import {
    SafeERC20Upgradeable as SafeERC20
} from "@openzeppelin/contracts-upgradeable/token/ERC20/utils/SafeERC20Upgradeable.sol";
import {
    SafeCastUpgradeable as SafeCast
} from "@openzeppelin/contracts-upgradeable/utils/math/SafeCastUpgradeable.sol";

// parents
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {
    ReentrancyGuardUpgradeable as ReentrancyGuard
} from "@openzeppelin/contracts-upgradeable/security/ReentrancyGuardUpgradeable.sol";
import {
    PausableUpgradeable as Pausable
} from "@openzeppelin/contracts-upgradeable/security/PausableUpgradeable.sol";
import {
    DaoAuthorizableUpgradeable as DaoAuthorizable
} from "@aragon/osx-commons-contracts/src/permission/auth/DaoAuthorizableUpgradeable.sol";
import {
    IDelegateUpdateVotingPower,
    IEscrowIVotesAdapter,
    IDelegateMoveVoteRecipient
} from "../delegation/IEscrowIVotesAdapter.sol";

/**
 * Diagram for the virtual start, showing the voting power for a lock
 * C is the current time when the lock is created
 * V is the virtual timestamp (potentially) in the past
 * E is the end time of the lock
 * So E-V is always the max time
 * By using V in the past, we can imagine that all locks were created with max time
 * keeping the Curve contract simple.

   |
   *     |
   | *   |
   |   * |
   |     +
   |     | *
   |     |   *
   |     |     *
   |     |       *
   |     |         *
   |     |           *
   +-----+-------------*--
   V     C             E

 * So, for instance:
 * - Shorter lock: virtualStart further in the past. e.g. a 1-year lock with a 4-year max puts its virtualStart, 3 years before recordedStart.
 * - Full-length lock: they're equal. When duration == maxTime, virtualStart == recordedStart.
 * The timeline ordering is:
 *   virtualStart  <=   recordedStart  <=  end
 * where
 *   end = virtualStart + maxTime = recordedStart + duration
 */
contract VotingEscrowDecreasing is
    IVotingEscrow,
    ReentrancyGuard,
    Pausable,
    DaoAuthorizable,
    UUPSUpgradeable
{
    using SafeERC20 for IERC20;
    using SafeCast for uint256;

    /// @notice Role required to manage the Escrow curve, this typically will be the DAO
    bytes32 public constant ESCROW_ADMIN_ROLE = keccak256("ESCROW_ADMIN");

    /// @notice Role required to pause the contract - can be given to emergency contracts
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER");

    /// @notice Role required to withdraw underlying tokens from the contract
    bytes32 public constant SWEEPER_ROLE = keccak256("SWEEPER");

    /// @dev enables splits without whitelisting
    address public constant SPLIT_WHITELIST_ANY_ADDRESS =
        address(uint160(uint256(keccak256("SPLIT_WHITELIST_ANY_ADDRESS"))));

    /*//////////////////////////////////////////////////////////////
                              NFT Data
    //////////////////////////////////////////////////////////////*/

    /// @notice Decimals of the voting power
    uint8 public constant decimals = 18;

    /// @notice Minimum deposit amount
    uint256 public minDeposit;

    /// @notice Auto-incrementing ID for the most recently created lock, does not decrease on withdrawal
    uint256 public lastLockId;

    /// @notice Total supply of underlying tokens deposited in the contract
    uint256 public totalLocked;

    /// @dev tracks the locked balance of each NFT
    mapping(uint256 => LockedBalanceDecreasing) private _locked;

    /*//////////////////////////////////////////////////////////////
                              Helper Contracts
    //////////////////////////////////////////////////////////////*/

    /// @notice Address of the underying ERC20 token.
    /// @dev Only tokens with 18 decimals and no transfer fees are supported
    address public token;

    /// @notice Address of the gauge voting contract.
    /// @dev We need to ensure votes are not left in this contract before allowing positing changes
    address public voter;

    /// @notice Address of the voting Escrow Curve contract that will calculate the voting power
    address public curve;

    /// @notice Address of the clock contract that manages epoch and voting periods
    address public clock;

    /// @notice Address of the NFT contract that is the lock
    address public lockNFT;

    bool private _lockNFTSet;

    /*//////////////////////////////////////////////////////////////
                            ADDED: in 1.2.0
    //////////////////////////////////////////////////////////////*/

    /// @notice Whitelisted contracts that are allowed to split
    mapping(address => bool) public splitWhitelisted;

    /// @notice Addess of the escrow ivotes adapter where delegations occur.
    address public ivotesAdapter;

    /*//////////////////////////////////////////////////////////////
                              Initialization
    //////////////////////////////////////////////////////////////*/

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(
        address _token,
        address _dao,
        address _clock,
        uint256 _initialMinDeposit
    ) external initializer {
        __ReentrancyGuard_init();
        __Pausable_init();
        __DaoAuthorizableUpgradeable_init(IDAO(_dao));

        if (IERC20Metadata(_token).decimals() != 18) revert MustBe18Decimals();
        token = _token;
        clock = _clock;
        minDeposit = _initialMinDeposit;
        emit MinDepositSet(_initialMinDeposit);
    }

    /// @notice Used to revert if admin tries to change the contract address 2nd time.
    modifier contractAlreadySet(address _contract) {
        if (_contract != address(0)) revert AddressAlreadySet();

        _;
    }

    /*//////////////////////////////////////////////////////////////
                              Admin Setters
    //////////////////////////////////////////////////////////////*/

    /// @notice Added in 1.2.0 to set the ivotes adapter
    function setIVotesAdapter(
        address _ivotesAdapter
    ) external auth(ESCROW_ADMIN_ROLE) contractAlreadySet(ivotesAdapter) {
        ivotesAdapter = _ivotesAdapter;
    }

    /// @notice Sets the curve contract that calculates the voting power
    function setCurve(address _curve) external auth(ESCROW_ADMIN_ROLE) contractAlreadySet(curve) {
        curve = _curve;
    }

    /// @notice Sets the voter contract that tracks votes
    function setVoter(address _voter) external auth(ESCROW_ADMIN_ROLE) {
        voter = _voter;
    }

    /// @notice Sets the clock contract that manages epoch and voting periods
    function setClock(address _clock) external auth(ESCROW_ADMIN_ROLE) contractAlreadySet(clock) {
        clock = _clock;
    }

    /// @notice Sets the NFT contract that is the lock
    /// @dev By default this can only be set once due to the high risk of changing the lock
    /// and having the ability to steal user funds.
    function setLockNFT(address _nft) external auth(ESCROW_ADMIN_ROLE) {
        if (_lockNFTSet) revert LockNFTAlreadySet();
        lockNFT = _nft;
        _lockNFTSet = true;
    }

    function pause() external auth(PAUSER_ROLE) {
        _pause();
    }

    function unpause() external auth(PAUSER_ROLE) {
        _unpause();
    }

    function setMinDeposit(uint256 _minDeposit) external auth(ESCROW_ADMIN_ROLE) {
        minDeposit = _minDeposit;
        emit MinDepositSet(_minDeposit);
    }

    /// @notice Split disabled by default, only whitelisted addresses can split.
    function setEnableSplit(
        address _account,
        bool _isWhitelisted
    ) external auth(ESCROW_ADMIN_ROLE) {
        splitWhitelisted[_account] = _isWhitelisted;
        emit SplitWhitelistSet(_account, _isWhitelisted);
    }

    /// @notice Enable split to any address without whitelisting
    function enableSplit() external auth(ESCROW_ADMIN_ROLE) {
        splitWhitelisted[SPLIT_WHITELIST_ANY_ADDRESS] = true;
        emit SplitWhitelistSet(SPLIT_WHITELIST_ANY_ADDRESS, true);
    }

    /// @notice Return true if any address is whitelisted or an `_account`.
    function canSplit(address _account) public view virtual returns (bool) {
        // Only allow split to whitelisted accounts.
        return splitWhitelisted[SPLIT_WHITELIST_ANY_ADDRESS] || splitWhitelisted[_account];
    }

    /*//////////////////////////////////////////////////////////////
                      Getters: ERC721 Functions
    //////////////////////////////////////////////////////////////*/

    function isApprovedOrOwner(address _spender, uint256 _tokenId) public view returns (bool) {
        return ILockDecreasing(lockNFT).isApprovedOrOwner(_spender, _tokenId);
    }

    function isApprovedOrOwnerOrWasOwner(address _spender, uint256 _tokenId) public view returns (bool) {
        return ILockDecreasing(lockNFT).isApprovedOrOwnerOrWasOwner(_spender, _tokenId);
    }

    /// @notice Fetch all NFTs owned by an address by leveraging the ERC721Enumerable interface
    /// @param _owner Address to query
    /// @return tokenIds Array of token IDs owned by the address
    function ownedTokens(address _owner) public view returns (uint256[] memory tokenIds) {
        ILockDecreasing enumerable = ILockDecreasing(lockNFT);
        uint256 balance = enumerable.balanceOf(_owner);
        uint256[] memory tokens = new uint256[](balance);
        for (uint256 i = 0; i < balance; i++) {
            tokens[i] = enumerable.tokenOfOwnerByIndex(_owner, i);
        }
        return tokens;
    }

    /*///////////////////////////////////////////////////////////////
                          Getters: Voting
    //////////////////////////////////////////////////////////////*/

    /// @return The voting power of the NFT at the current block
    function votingPower(uint256 _tokenId) public view returns (uint256) {
        return votingPowerAt(_tokenId, block.timestamp);
    }

    /// @return The voting power of the NFT at a specific timestamp
    function votingPowerAt(uint256 _tokenId, uint256 _t) public view returns (uint256) {
        return IEscrowCurve(curve).votingPowerAt(_tokenId, _t);
    }

    /// @return The total voting power at the current block
    function totalVotingPower() external view returns (uint256) {
        return totalVotingPowerAt(block.timestamp);
    }

    /// @return The total voting power at a specific timestamp
    function totalVotingPowerAt(uint256 _timestamp) public view returns (uint256) {
        return IEscrowCurve(curve).supplyAt(_timestamp);
    }

    /// @return The details of the underlying lock for a given veNFT
    function locked(uint256 _tokenId) external view returns (LockedBalance memory) {
        return _locked[_tokenId].lockedBalance;
    }

    function ownerOf(uint256 _tokenId) external view returns (address) {
        return ILockDecreasing(lockNFT).ownerOf(_tokenId);
    }

    /// @return accountVotingPower The voting power of an account at the current block
    /// @dev We cannot do historic voting power at this time because we don't current track
    /// histories of token transfers.
    function votingPowerForAccount(
        address _account
    ) external view returns (uint256 accountVotingPower) {
        uint256[] memory tokens = ownedTokens(_account);

        for (uint256 i = 0; i < tokens.length; i++) {
            accountVotingPower += votingPowerAt(tokens[i], block.timestamp);
        }
    }

    /// @notice Checks if the NFT is currently voting. We require the user to reset their votes if so.
    function isVoting(uint256 _tokenId) external view returns (bool) {
        if (voter == address(0)) return false;

        // If token doesn't exist, it reverts.
        address owner = ILockDecreasing(lockNFT).ownerOf(_tokenId);

        // If token is not delegated, delegatee wouldn't exist, so we return false.
        bool isTokenDelegated = IEscrowIVotesAdapter(ivotesAdapter).tokenIsDelegated(_tokenId);
        if (!isTokenDelegated) return false;

        // If token is delegated, it will always have a delegatee.
        address delegatee = IEscrowIVotesAdapter(ivotesAdapter).delegates(owner);

        return IAddressGaugeVoter(voter).isVoting(delegatee);
    }

    /*//////////////////////////////////////////////////////////////
                              ESCROW LOGIC
    //////////////////////////////////////////////////////////////*/

    function createLock(uint256 _value, uint256 _duration) external nonReentrant whenNotPaused returns (uint256) {
        return _createLockFor(_value, _duration, _msgSender());
    }

    /// @notice Creates a lock on behalf of someone else.
    function createLockFor(
        uint256 _value,
        uint256 _duration,
        address _to
    ) external nonReentrant whenNotPaused returns (uint256) {
        return _createLockFor(_value, _duration, _to);
    }

    /// @dev Deposit `_value` tokens for `_to` starting at next deposit interval
    /// @param _value Amount to deposit
    /// @param _duration For how long the tokens are locked in the NFT
    /// @param _to Address to deposit
    function _createLockFor(uint256 _value, uint256 _duration, address _to) internal returns (uint256) {
        // Only the amount that actually contributes to voting power gets locked.
        // The remainder stays in the sender's wallet.
        _value = _getFlooredAmount(_value);

        _requireNonZeroAmount(_value);
        if (_value < minDeposit) revert AmountTooSmall();

        // query the duration lib to get the last time we could deposit
        uint256 recordedStart = IClock(clock).nextCheckpointTs();
        // To keep LinearDecreasingCurve simple, we create a virtual timestamp <= current timestamp,
        // so that it seems that all locks were created with max duration
        // See diagram in the contract header
        // Inside it checks duration is correct
        uint256 virtualStart = _getVirtualStart(recordedStart, _duration);

        // increment the total locked supply and get the new tokenId
        totalLocked += _value;
        uint256 newTokenId = ++lastLockId;

        // write the lock and checkpoint the voting power
        LockedBalanceDecreasing memory lock = LockedBalanceDecreasing(
            LockedBalance(_value.toUint208(), virtualStart.toUint48()),
            recordedStart
        );
        _locked[newTokenId] = lock;

        // we don't allow edits in this implementation, so only the new lock is used
        _checkpoint(newTokenId, LockedBalanceDecreasing(LockedBalance(0, 0), 0), lock);

        _transferLockedTokens(_value);

        // Update `_to`'s delegate power.
        _moveDelegateVotes(address(0), _to, newTokenId, lock);

        // mint the NFT before and emit the event to complete the lock
        ILockDecreasing(lockNFT).mint(_to, newTokenId);

        emit Deposit(_to, newTokenId, recordedStart, virtualStart, _duration, _value, totalLocked);

        return newTokenId;
    }

    function getVirtualStart(uint256 _recordedStart, uint256 _duration) external view returns(uint256) {
        uint256 nextEffectiveStart = IClock(clock).nextCheckpointTs(_recordedStart);
        return _getVirtualStart(nextEffectiveStart, _duration);
    }

    // @dev: All params here are multiples of checkpointInterval, so the result will be too
    function _getVirtualStart(uint256 _recordedStart, uint256 _duration) internal view returns(uint256) {
        uint256 maxTime = IEscrowCurve(curve).maxTime();
        _checkDuration(_duration, maxTime);
        // To keep LinearDecreasingCurve simple, we create a virtual timestamp <= current timestamp,
        // so that it seems that all locks were created with max duration
        return _recordedStart + _duration - maxTime;
    }

    function lockPermanent(uint256 _tokenId) external whenNotPaused {
        (address sender, address owner) = _checkOwner(_tokenId);

        LockedBalanceDecreasing memory oldLocked = _locked[_tokenId];
        LockedBalanceDecreasing memory newLocked;
        _requireLockExists(oldLocked);
        _requireLockNotPermanent(oldLocked);
        uint256 nextEffectiveStart = IClock(clock).nextCheckpointTs();
        _requireLockNotExpired(oldLocked, nextEffectiveStart);

        uint256 amount = oldLocked.lockedBalance.amount;
        newLocked.lockedBalance.amount = amount.toUint208();
        newLocked.lockedBalance.start = 0;
        newLocked.recordedStart = nextEffectiveStart;
        _checkpoint(_tokenId, _locked[_tokenId], newLocked);
        _locked[_tokenId] = newLocked;

        IEscrowIVotesAdapter(ivotesAdapter).updateDelegateVotes(owner, _tokenId, oldLocked.lockedBalance, newLocked.lockedBalance);

        emit LockPermanent(sender, _tokenId, amount, nextEffectiveStart);
    }

    function unlockPermanent(uint256 _tokenId) external whenNotPaused {
        (address sender, address owner) = _checkOwner(_tokenId);

        LockedBalanceDecreasing memory oldLocked = _locked[_tokenId];
        LockedBalanceDecreasing memory newLocked;
        _requireLockPermanent(oldLocked);

        uint256 amount = oldLocked.lockedBalance.amount;
        // query the duration lib to get the last time we could deposit
        uint256 recordedStart = IClock(clock).nextCheckpointTs();
        newLocked.lockedBalance.amount = amount.toUint208();
        // It's locked for the max time. The virtual start will equal the effective start, no shift.
        // To avoid that someone can have max power for a while and then shortcut an quick unlock.
        newLocked.lockedBalance.start = uint48(recordedStart);
        newLocked.recordedStart = recordedStart;

        _checkpoint(_tokenId, _locked[_tokenId], newLocked);
        _locked[_tokenId] = newLocked;

        IEscrowIVotesAdapter(ivotesAdapter).updateDelegateVotes(owner, _tokenId, oldLocked.lockedBalance, newLocked.lockedBalance);

        emit UnlockPermanent(sender, _tokenId, amount, recordedStart);
    }

    function increaseAmount(uint256 _tokenId, uint256 _value) external whenNotPaused {
        (,address owner) = _checkOwner(_tokenId);
        // Only the amount that actually contributes to voting power gets locked.
        // The remainder stays in the sender's wallet.
        _value = _getFlooredAmount(_value);

        _requireNonZeroAmount(_value);
        LockedBalanceDecreasing memory oldLocked = _locked[_tokenId];
        LockedBalanceDecreasing memory newLocked;
        _requireLockExists(oldLocked);
        _requireLockNotExpired(oldLocked);

        uint256 nextEffectiveStart = IClock(clock).nextCheckpointTs();
        newLocked.lockedBalance.amount = oldLocked.lockedBalance.amount + _value.toUint208();
        newLocked.lockedBalance.start = oldLocked.lockedBalance.start;
        newLocked.recordedStart = nextEffectiveStart;
        // increment the total locked supply
        totalLocked += _value;

        _checkpoint(_tokenId, _locked[_tokenId], newLocked);
        _locked[_tokenId] = newLocked;

        IEscrowIVotesAdapter(ivotesAdapter).updateDelegateVotes(owner, _tokenId, oldLocked.lockedBalance, newLocked.lockedBalance);

        _transferLockedTokens(_value);

        uint256 maxTime = IEscrowCurve(curve).maxTime();
        uint256 duration;
        // Duration only makes sense for non permanen locks. Anyway this is only for the event, and we are not changing duration here.
        if (newLocked.lockedBalance.start > 0) {
            duration = newLocked.lockedBalance.start + maxTime - newLocked.recordedStart;
        }

        emit Deposit(owner, _tokenId, nextEffectiveStart, newLocked.lockedBalance.start, duration, _value, totalLocked);
    }

    function increaseUnlockTime(uint256 _tokenId, uint256 _duration) external whenNotPaused {
        (,address owner) = _checkOwner(_tokenId);
        LockedBalanceDecreasing memory oldLocked = _locked[_tokenId];
        LockedBalanceDecreasing memory newLocked;
        _requireLockExists(oldLocked);
        _requireLockNotPermanent(oldLocked);

        uint256 maxTime = IEscrowCurve(curve).maxTime();
        _checkDuration(_duration, maxTime);
        uint256 nextEffectiveStart = IClock(clock).nextCheckpointTs();
        // We already checked lock is not permanent, so end time makes sense
        uint256 endTime = _requireLockNotExpired(oldLocked, nextEffectiveStart, maxTime);
        uint256 unlockTime = nextEffectiveStart + _duration;
        if (unlockTime <= endTime) revert DurationNotIncreased();

        uint256 amount = oldLocked.lockedBalance.amount;
        newLocked.lockedBalance.amount = amount.toUint208();
        uint256 virtualStart = _getVirtualStart(nextEffectiveStart, _duration);
        newLocked.lockedBalance.start = virtualStart.toUint48();
        newLocked.recordedStart = nextEffectiveStart;

        _checkpoint(_tokenId, _locked[_tokenId], newLocked);
        _locked[_tokenId] = newLocked;

        IEscrowIVotesAdapter(ivotesAdapter).updateDelegateVotes(owner, _tokenId, oldLocked.lockedBalance, newLocked.lockedBalance);

        emit Deposit(owner, _tokenId, nextEffectiveStart, virtualStart, _duration, amount, totalLocked);
    }

    function isPermanent(uint256 _tokenId) external view returns (bool) {
        LockedBalanceDecreasing memory locked_ = _locked[_tokenId];
        return locked_.lockedBalance.amount > 0 && locked_.lockedBalance.start == 0;
    }

    function _requireLockExists(LockedBalanceDecreasing memory locked_) internal pure {
        if (locked_.lockedBalance.amount == 0) revert NoLockFound();
    }

    function _requireLockNotExpired(LockedBalanceDecreasing memory _lock) internal view returns (uint256) {
        uint256 maxTime = IEscrowCurve(curve).maxTime();
        uint256 nextEffectiveStart = IClock(clock).nextCheckpointTs();
        return _requireLockNotExpired(_lock, nextEffectiveStart, maxTime);
    }

    function _requireLockNotExpired(LockedBalanceDecreasing memory _lock, uint256 _nextEffectiveStart) internal view returns (uint256) {
        uint256 maxTime = IEscrowCurve(curve).maxTime();
        return _requireLockNotExpired(_lock, _nextEffectiveStart, maxTime);
    }

    function _requireLockNotExpired(LockedBalanceDecreasing memory _lock, uint256 _nextEffectiveStart, uint256 _maxTime) internal pure returns (uint256) {
        uint256 start = _lock.lockedBalance.start;
        if (_isLockExpired(start, _nextEffectiveStart, _maxTime, _lock.lockedBalance.amount)) revert LockExpired();

        // return value is only used for non permanent locks
        return start + _maxTime;
    }

    // When withdrawing, we want to check current timestamp, not next checkpoint
    function isLockCurrentlyExpired(uint256 _tokenId) public view returns (bool) {
        LockedBalanceDecreasing memory locked_ = _locked[_tokenId];
        uint256 start = locked_.lockedBalance.start;
        uint256 maxTime = IEscrowCurve(curve).maxTime();
        uint256 amount = locked_.lockedBalance.amount;
        return _isLockExpired(start, block.timestamp, maxTime, amount);
    }

    function isLockExpiredAtNextCheckpoint(uint256 _tokenId) external view returns (bool) {
        LockedBalanceDecreasing memory locked_ = _locked[_tokenId];
        uint256 start = locked_.lockedBalance.start;
        uint256 nextEffectiveStart = IClock(clock).nextCheckpointTs();
        uint256 maxTime = IEscrowCurve(curve).maxTime();
        uint256 amount = locked_.lockedBalance.amount;
        return _isLockExpired(start, nextEffectiveStart, maxTime, amount);
    }

    function _isLockExpired(uint256 _start, uint256 _when, uint256 _maxTime, uint256 _amount) internal pure returns (bool) {
        // Burnt or non-existent locks
        if (_amount == 0) return true;

        // Permanent locks
        if (_start == 0) return false;

        uint256 endTime = _start + _maxTime;
        return endTime <= _when;
    }

    function _requireLockPermanent(LockedBalanceDecreasing memory _lock) internal pure {
        if (_lock.lockedBalance.start > 0) revert NotPermanentLock();
    }

    function _requireLockNotPermanent(LockedBalanceDecreasing memory _lock) internal pure {
        if (_lock.lockedBalance.start == 0) revert PermanentLock();
    }

    function _transferLockedTokens(uint256 _value) internal {
        uint256 balanceBefore = IERC20(token).balanceOf(address(this));

        // transfer the tokens into the contract
        IERC20(token).safeTransferFrom(_msgSender(), address(this), _value);

        // we currently don't support tokens that adjust balances on transfer
        if (IERC20(token).balanceOf(address(this)) != balanceBefore + _value) {
            revert TransferBalanceIncorrect();
        }
    }

    /// @inheritdoc IMerge
    function merge(uint256 _from, uint256 _to) public whenNotPaused {
        address sender = _msgSender();

        if (_from == _to) revert SameNFT();

        address ownerFrom = ILockDecreasing(lockNFT).ownerOf(_from);
        address ownerTo = ILockDecreasing(lockNFT).ownerOf(_to);

        // Both nfts must have the same owner.
        if (ownerFrom != ownerTo) revert NotSameOwner();

        // sender can either be approved or owner.
        if (!isApprovedOrOwner(sender, _from) || !isApprovedOrOwner(sender, _to)) {
            revert NotApprovedOrOwner();
        }

        LockedBalanceDecreasing memory oldLockedFrom = _locked[_from];
        LockedBalanceDecreasing memory oldLockedTo = _locked[_to];

        if (!canMerge(oldLockedFrom.lockedBalance, oldLockedTo.lockedBalance)) {
            revert CannotMerge(_from, _to);
        }

        // We only need to check one, as `canMerge` checks that they share the same timing
        _requireLockNotExpired(oldLockedFrom);

        // We only allow merge when both tokens have the same owner.
        // After the merge, owner still should have the same voting power
        // as one token gets merged into another. For this reason,
        // We call `_moveDelegateVotes` with empty locked, so it doesn't
        // reduce/increase the same voting power for gas efficiency.
        IEscrowIVotesAdapter(ivotesAdapter).mergeDelegateVotes(
            IDelegateMoveVoteRecipient.TokenLock(ownerFrom, _from, oldLockedFrom.lockedBalance),
            IDelegateMoveVoteRecipient.TokenLock(ownerFrom, _to, oldLockedTo.lockedBalance)
        );

        uint256 recordedStart = IClock(clock).nextCheckpointTs();

        // Update for `_from`.
        ILockDecreasing(lockNFT).burn(_from);
        _locked[_from] = LockedBalanceDecreasing(LockedBalance(0, 0), 0);
        _checkpoint(_from, oldLockedFrom, LockedBalanceDecreasing(LockedBalance(0, oldLockedFrom.lockedBalance.start), recordedStart));

        // update for `_to`.
        uint208 newLockedAmount = oldLockedFrom.lockedBalance.amount + oldLockedTo.lockedBalance.amount;
        LockedBalanceDecreasing memory newOldLockedTo = LockedBalanceDecreasing(
            LockedBalance(newLockedAmount, oldLockedTo.lockedBalance.start),
            recordedStart
        );
        _checkpoint(_to, oldLockedTo, newOldLockedTo);
        _locked[_to] = newOldLockedTo;

        emit Merged(sender, _from, _to, oldLockedFrom.lockedBalance.amount, oldLockedTo.lockedBalance.amount, newLockedAmount);
    }

    /// @inheritdoc IMerge
    function canMerge(
        LockedBalance memory _fromLocked,
        LockedBalance memory _toLocked
    ) public pure returns (bool) {
        // Tokens must have the same start dates
        return _toLocked.start == _fromLocked.start;
    }

    /// @inheritdoc ISplit
    function split(uint256 _from, uint256 _value) public whenNotPaused returns (uint256) {
        // Both resulting amounts have to stay aligned with the curve's flooring
        // step, otherwise the locks would stop being exactly additive.
        _value = _getFlooredAmount(_value);

        _requireNonZeroAmount(_value);

        (address sender, address owner) = _checkOwner(_from);

        if (!canSplit(owner)) revert SplitNotWhitelisted();

        LockedBalanceDecreasing memory locked_ = _locked[_from];
        if (locked_.lockedBalance.amount <= _value) revert SplitAmountTooBig();

        // Ensure that amounts of new tokens will be greater than `minDeposit`.
        uint208 amount1 = locked_.lockedBalance.amount - _value.toUint208();
        uint208 amount2 = _value.toUint208();
        if (amount1 < minDeposit || amount2 < minDeposit) {
            revert AmountTooSmall();
        }

        uint256 recordedStart = IClock(clock).nextCheckpointTs();
        // update for `_from`.
        LockedBalanceDecreasing memory newFromLocked = LockedBalanceDecreasing(
            LockedBalance(amount1, locked_.lockedBalance.start),
            recordedStart
        );
        _checkpoint(_from, locked_, newFromLocked);
        _locked[_from] = newFromLocked;

        uint256 newTokenId = ++lastLockId;

        // owner gets minted a new tokenId. Since `split` function
        // just splits the same amount into two tokenIds, there's no need
        // to update voting power on ivotesAdapter, as total doesn't change.
        // We still call `_moveDelegateVotes` with zero LockedBalance to
        // make sure we update delegatee's token count due to newtokenId.
        IEscrowIVotesAdapter(ivotesAdapter).splitDelegateVotes(
            IDelegateMoveVoteRecipient.TokenLock(owner, _from, LockedBalance(0, 0)),
            IDelegateMoveVoteRecipient.TokenLock(owner, newTokenId, LockedBalance(0, 0))
        );

        // update for `newTokenId`.
        locked_.lockedBalance.amount = amount2;
        locked_.recordedStart = recordedStart;
        _locked[newTokenId] = locked_;
        _checkpoint(newTokenId, LockedBalanceDecreasing(LockedBalance(0, 0), 0), locked_);
        ILockDecreasing(lockNFT).mint(owner, newTokenId);

        emit Split(_from, newTokenId, sender, amount1, amount2);

        return newTokenId;
    }

    function _checkOwner(uint256 _tokenId) internal view returns (address, address) {
        address sender = _msgSender();

        // For some erc721, `ownerOf` reverts and for some,
        // it returns address(0). For safety, if it doesn't revert,
        // we also check if it's not address(0).
        address owner = ILockDecreasing(lockNFT).ownerOf(_tokenId);
        if (owner == address(0)) revert NoOwner();

        // Sender must either be approved or the owner.
        if (!isApprovedOrOwner(sender, _tokenId)) revert NotApprovedOrOwner();

        return (sender, owner);
    }

    function _requireNonZeroAmount(uint256 _amount) internal pure {
        if (_amount == 0) revert ZeroAmount();
    }

    /// @dev Floors `_amount` to a multiple of the curve's linear denominator, i.e. the
    ///      same amount the curve floors internally to make locks reach zero exactly at
    ///      expiry. Because every locked amount is stored aligned, the curve's flooring
    ///      becomes the identity and voting power is exactly additive:
    ///      `vp(a) + vp(b) == vp(a + b)`, which the delegation checkpoints rely on.
    ///      Any remainder is left in the caller's wallet.
    function _getFlooredAmount(uint256 _amount) internal view returns (uint256) {
        return IEscrowCurve(curve).getFlooredAmount(_amount);
    }

    function _checkDuration(uint256 _duration, uint256 _maxTime) internal view {
        uint256 checkpointInterval = IClock(clock).checkpointInterval();
        if(_duration > _maxTime) revert DurationTooLong();
        if(_duration < checkpointInterval) revert DurationTooShort();
        if (_duration > _duration / checkpointInterval * checkpointInterval) revert DurationNotMultipleOfInterval();
    }

    /// @notice Record per-user data to checkpoints. Used by VotingEscrow system.
    /// @param _tokenId NFT token ID.
    /// @dev Old locked balance is unused in the increasing case, at least in this implementation.
    /// @param _fromLocked New locked amount / start lock time for the user
    /// @param _newLocked New locked amount / start lock time for the user
    function _checkpoint(
        uint256 _tokenId,
        LockedBalanceDecreasing memory _fromLocked,
        LockedBalanceDecreasing memory _newLocked
    ) private {
        IEscrowCurve(curve).checkpoint(_tokenId, _fromLocked, _newLocked);
    }

    /*//////////////////////////////////////////////////////////////
                        Exit and Withdraw Logic
    //////////////////////////////////////////////////////////////*/

    // Withdrawal is only possible when lock has expired.
    // Then voting power is zero, so token cannot be voting.

    /// @notice Withdraws tokens from the contract
    function withdraw(uint256 _tokenId) external nonReentrant whenNotPaused {
        (address sender, address owner) = _checkOwner(_tokenId);

        // Cannot withdraw until lock expires
        if (!isLockCurrentlyExpired(_tokenId)) revert CannotWithdrawUntilExpiry();

        LockedBalanceDecreasing memory oldLocked = _locked[_tokenId];
        uint256 value = oldLocked.lockedBalance.amount;

        // clear out the token data
        _locked[_tokenId] = LockedBalanceDecreasing(LockedBalance(0, 0), 0);
        totalLocked -= value;

        // Clean up delegation state before burning.
        _moveDelegateVotes(owner, address(0), _tokenId, oldLocked);

        // Burn the NFT and transfer the tokens to the user
        ILockDecreasing(lockNFT).burn(_tokenId);

        IERC20(token).safeTransfer(sender, value);

        emit Withdraw(sender, _tokenId, value, block.timestamp, totalLocked);
    }

    /// @notice withdraw excess tokens from the contract - possibly by accident
    function sweep() external nonReentrant auth(SWEEPER_ROLE) {
        // if there are extra tokens in the contract
        // balance will be greater than the total locked
        uint balance = IERC20(token).balanceOf(address(this));
        uint excess = balance - totalLocked;

        // if there isn't revert the tx
        if (excess == 0) revert NothingToSweep();

        // if there is, send them to the caller
        IERC20(token).safeTransfer(_msgSender(), excess);
        emit Sweep(_msgSender(), excess);
    }

    /// @notice the sweeper can send NFTs mistakenly sent to the contract to a designated address
    /// @param _tokenId the tokenId to sweep - must be currently in this contract
    /// @param _to the address to send the NFT to - must be a whitelisted address for transfers
    function sweepNFT(uint256 _tokenId, address _to) external nonReentrant auth(SWEEPER_ROLE) {
        // if the token id is not in the contract, revert
        if (ILockDecreasing(lockNFT).ownerOf(_tokenId) != address(this)) revert NothingToSweep();

        ILockDecreasing(lockNFT).transferFrom(address(this), _to, _tokenId);
        emit SweepNFT(_to, _tokenId);
    }

    /*//////////////////////////////////////////////////////////////
                        Moving Delegation Votes Logic
    //////////////////////////////////////////////////////////////*/

    /// @inheritdoc IDelegateMoveVoteCaller
    function moveDelegateVotes(address _from, address _to, uint256 _tokenId) public whenNotPaused {
        if (msg.sender != lockNFT) revert OnlyLockNFT();
        LockedBalanceDecreasing memory locked_ = _locked[_tokenId];

        _moveDelegateVotes(_from, _to, _tokenId, locked_);
    }

    function _moveDelegateVotes(
        address _from,
        address _to,
        uint256 _tokenId,
        LockedBalanceDecreasing memory _lockedBalanceDecreasing
    ) private {
        IEscrowIVotesAdapter(ivotesAdapter).moveDelegateVotes(_from, _to, _tokenId, _lockedBalanceDecreasing.lockedBalance);
    }

    function updateVotingPower(address _from, address _to) external whenNotPaused {
        if (voter == address(0)) return;

        if (msg.sender != ivotesAdapter) revert OnlyIVotesAdapter();

        IAddressGaugeVoter(voter).updateVotingPower(_from, _to);
    }

    /*///////////////////////////////////////////////////////////////
                            UUPS Upgrade
    //////////////////////////////////////////////////////////////*/

    /// @notice Returns the address of the implementation contract in the [proxy storage slot](https://eips.ethereum.org/EIPS/eip-1967) slot the [UUPS proxy](https://eips.ethereum.org/EIPS/eip-1822) is pointing to.
    /// @return The address of the implementation contract.
    function implementation() public view returns (address) {
        return _getImplementation();
    }

    /// @notice Internal method authorizing the upgrade of the contract via the [upgradeability mechanism for UUPS proxies](https://docs.openzeppelin.com/contracts/4.x/api/proxy#UUPSUpgradeable) (see [ERC-1822](https://eips.ethereum.org/EIPS/eip-1822)).
    function _authorizeUpgrade(address) internal virtual override auth(ESCROW_ADMIN_ROLE) {}

    /// @dev Reserved storage space to allow for layout changes in the future.
    uint256[39] private __gap;
}
