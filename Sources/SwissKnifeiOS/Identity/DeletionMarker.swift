// packages/swiss-knife-ios/Sources/SwissKnifeiOS/Identity/DeletionMarker.swift
//
// What the SDK remembers about account deletions on this device (spec §12.3).
// The Keychain item holds, as one `DeletionState`:
//
//   - `version`: the format (1). Any other value is corrupt (below).
//   - the MARKER (`marker`, at most one): the deletion or reset in flight on
//     the current identity. Phase `quiet` is written before the Door A
//     request; phase `acked` once the server acknowledged it (or, for a reset
//     with no Door A request, when the reset began) and the native queues
//     were dropped, before the ids rotate. While a marker exists in either
//     phase the device is in quiet mode: nothing leaves it but the deletion
//     request (`DeletionStore.holdsTraffic`). A Door A marker carries the
//     request's idempotency key and the anonymous id it deletes.
//   - RECEIPTS (`receipts`, at most 3, the oldest dropped, none older than 30
//     days): Door A deletions of earlier identities, kept after the reset for
//     `Identity.deletionStatus()`: each keeps the request's key and the old,
//     deleted anonymous id. A `deferred` receipt is one whose request was
//     never acknowledged (the bounded wait gave up holding the device); it is
//     sent again at configure until it is, for up to 30 days. A receipt never
//     holds the device.
//   - `jsStateDropPending` (and since when): native finished a reset the
//     host (React Native) did not finish in time.
//   - the owed post-reset settle: `postResetSettlePending`, the id of the
//     reset that last began to owe it (`postResetSettleGeneration`), and the
//     SHA-256 digest of the deleted signed-in user's `appAccountToken`
//     (`postResetSettleTokenDigest`, with when it was recorded; dropped with
//     the flag, or after 30 days). Never the raw user id.
//   - `heldTransactions`: unfinished StoreKit transaction ids held for a
//     deleted subject's claim, with why. No identity. Kept in their own
//     Keychain item (below).
//
// All but the held transactions is one JSON value in one Keychain item
// (account `deletion-state`); the held transactions are a second item beside
// it (account `deletion-held-transactions`). Both are under the DeviceID's
// service and with its attributes (AfterFirstUnlockThisDeviceOnly, not
// synchronizable), so they survive a reinstall exactly as the DeviceID does.
// Every write is synchronous, and "replace the marker with a receipt" is one
// write. A change to both items writes the held transactions first, so a
// kill between the two never leaves a reset marker without the claims its
// phase 1 held (`persistLocked`). Reads go through an in-memory copy of both that every write
// refreshes, so the quiet check costs a lock in every sender, and the first
// read in a cold process (a background launch, a crash reporter started
// before configure) loads the persisted state before anything is sent.
//
// An item that cannot be READ (the Keychain before the first unlock) is
// unknown: quiet, writes refused, read again later. This holds for either
// item. A deletion state that reads but is CORRUPT (undecodable, empty, an
// unknown version, an invalid marker or receipt) is replaced at once by a
// fresh state whose only content is an `acked` reset marker: the complete
// local reset then runs as for any reset the SDK started itself (at
// configure, or through the host), and the device runs normally after it
// (spec §12.3, PR B decision D14). The held transactions are not part of it
// and are kept: losing one would let a later plain post consume a claimable
// consumable uncredited. Their item is read leniently (a reason this build
// does not know is skipped); one that does not parse holds nothing and is
// removed.

import CryptoKit
import Foundation
import Security

// MARK: - Records

/// The deletion or reset in flight on the current identity.
internal struct DeletionMarker: Codable, Equatable, Sendable {

    enum Phase: String, Codable, Sendable {
        /// Written before the Door A request; nothing else leaves the device.
        case quiet
        /// Acknowledged (or a reset began): native queues dropped, ids not
        /// rotated yet. Finished by `finishDeletion()` (React Native), at
        /// configure, or by the native fallback.
        case acked
    }

    /// What finishing the reset leaves behind.
    enum Leaves: String, Codable, Sendable {
        /// A Door A deletion the server acknowledged: a receipt.
        case receipt
        /// A Door A deletion the bounded wait gave up on: a deferred receipt.
        case deferredReceipt
        /// A reset with no Door A request (`wipe`, `resetAfterServerDeletion`,
        /// `subject_deleted`): nothing.
        case nothing
    }

    static let currentVersion = 1

    var version: Int = DeletionMarker.currentVersion
    /// Distinguishes one marker from the next (a finish or a fallback acts on
    /// the marker it was started for only).
    var id: String = UUID().uuidString
    /// Door A only: the key every repeat of the request carries.
    var idempotencyKey: String?
    /// Door A only: the anonymous id the request deletes.
    var anonymousId: String?
    var createdAt: Date
    var attempts: Int = 0
    var lastAttemptAt: Date?
    /// The earliest the next automatic repeat may be sent (backoff).
    var nextAttemptAt: Date?
    var deletionId: String?
    var phase: Phase
    var leaves: Leaves
    /// The server's answer once acknowledged: "deleted" | "in_progress".
    var lastStatus: String?
    var background: String?
    /// Started by the SDK itself (a `subject_deleted` answer, the bounded
    /// wait), not by a call the host is waiting on.
    var nativeInitiated: Bool = false
    /// Whether finishing this reset owes the post-reset settle (spec §12.3
    /// step 7.2: the store's unfinished transactions posted under the new id
    /// with `restore: true`): a Door A acknowledgement, the bounded wait and
    /// `resetAfterServerDeletion()` do; `wipe()` and the `subject_deleted`
    /// reset do not (the purchase that got the answer is posted again by its
    /// own caller, §12.6 step 3). A marker stored before the flag existed
    /// decodes as `true`.
    var settle: Bool = true

    var isDoorA: Bool { idempotencyKey != nil }

    /// Not a plain wipe: the server deleted (or is deleting) the identity this
    /// reset rotates away.
    var countsAsServerDeletion: Bool { settle || nativeInitiated || isDoorA }

    /// Whether the flow can act on this marker. One it cannot would hold the
    /// device for ever: a `quiet` marker with no request to send (no key or
    /// no anonymous id), or a request with half its fields.
    var isValid: Bool {
        guard version == Self.currentVersion, !id.isEmpty, attempts >= 0 else { return false }
        guard (idempotencyKey == nil) == (anonymousId == nil),
              idempotencyKey?.isEmpty != true, anonymousId?.isEmpty != true
        else { return false }
        // A quiet marker waits for its request's answer; a receipt records
        // a request.
        if phase == .quiet || leaves != .nothing { return isDoorA }
        return true
    }

    /// The marker that replaces a corrupt state: a reset with no Door A
    /// request that owes no settle (as a wipe), finished like any other.
    static func resetForCorruptState(at date: Date) -> DeletionMarker {
        DeletionMarker(createdAt: date, phase: .acked, leaves: .nothing, nativeInitiated: false, settle: false)
    }
}

extension DeletionMarker {
    /// Every field read with `decodeIfPresent` where it has a default, so a
    /// marker written by an earlier build still decodes (a failed decode is
    /// a corrupt state, which resets the device).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? DeletionMarker.currentVersion
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        idempotencyKey = try c.decodeIfPresent(String.self, forKey: .idempotencyKey)
        anonymousId = try c.decodeIfPresent(String.self, forKey: .anonymousId)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        attempts = try c.decodeIfPresent(Int.self, forKey: .attempts) ?? 0
        lastAttemptAt = try c.decodeIfPresent(Date.self, forKey: .lastAttemptAt)
        nextAttemptAt = try c.decodeIfPresent(Date.self, forKey: .nextAttemptAt)
        deletionId = try c.decodeIfPresent(String.self, forKey: .deletionId)
        phase = try c.decode(Phase.self, forKey: .phase)
        leaves = try c.decode(Leaves.self, forKey: .leaves)
        lastStatus = try c.decodeIfPresent(String.self, forKey: .lastStatus)
        background = try c.decodeIfPresent(String.self, forKey: .background)
        nativeInitiated = try c.decodeIfPresent(Bool.self, forKey: .nativeInitiated) ?? false
        settle = try c.decodeIfPresent(Bool.self, forKey: .settle) ?? true
    }
}

/// A Door A deletion of an earlier identity.
internal struct DeletionReceipt: Codable, Equatable, Sendable {
    var idempotencyKey: String
    /// The old, deleted anonymous id. Never sent with the current identity's
    /// traffic.
    var anonymousId: String
    var createdAt: Date
    var deletionId: String?
    var attempts: Int
    /// "deleted" | "in_progress" | "abandoned", or nil while deferred.
    var lastStatus: String?
    var background: String?
    /// Never acknowledged: sent again at configure, with backoff.
    var deferred: Bool
    var nextAttemptAt: Date?

    /// A receipt with no request to replay is corrupt.
    var isValid: Bool { !idempotencyKey.isEmpty && !anonymousId.isEmpty && attempts >= 0 }
}

/// Everything in the one Keychain item.
internal struct DeletionState: Codable, Equatable, Sendable {
    static let currentVersion = 1
    static let maxReceipts = 3

    var version: Int = DeletionState.currentVersion
    var marker: DeletionMarker?
    /// Oldest first.
    var receipts: [DeletionReceipt] = []
    /// Native finished a reset the host (React Native) did not finish within
    /// its window: the host still has to drop its own state. Cleared by
    /// `finishDeletion()` / `acknowledgeJsStateDropped()`.
    var jsStateDropPending: Bool = false
    var jsStateDropPendingSince: Date?
    /// A reset owes the post-reset settle (the unfinished transactions posted
    /// under the new id with `restore: true`) and it has not completed: the
    /// purchase engine could not post yet, or a post failed. Run again at
    /// the next configure and foreground until every post is recorded.
    var postResetSettlePending: Bool = false
    /// A fresh random value each time a reset that owes the settle begins:
    /// a settle clears the flag only when this is still the value it
    /// started with, so a later reset that began while it ran keeps the
    /// settle it owes.
    var postResetSettleGeneration: String?
    /// The SHA-256 hex digest of the `appAccountToken` of the signed-in
    /// identity whose reset owes that settle (its user id, when a UUID; the
    /// digest of its lowercase RFC 4122 string, `settleTokenDigest`): the
    /// settle claims that identity's own unfinished transactions for the new
    /// id, never another account's (spec §12.3 step 7.2, D2/D5), by comparing
    /// each transaction's token the same way. The raw id is never stored
    /// (D15). Written with the reset's `acked` marker, before anything of the
    /// identity is dropped, so a kill anywhere before the settle runs keeps
    /// it; cleared with `postResetSettlePending`, and dropped after 30 days
    /// whatever. nil: only untagged transactions are claimed.
    var postResetSettleTokenDigest: String?
    /// When `postResetSettleTokenDigest` was recorded.
    var postResetSettleTokenDigestAt: Date?
    /// Unfinished StoreKit transactions the backend holds under a deleted
    /// subject (by transaction id; no identity is kept). Each stays
    /// unfinished until a post with `restore: true` is recorded, so a
    /// consumable is never finished (consumed) without being credited, and a
    /// kill or a failed post does not lose the claim (spec §10.4, §12.6).
    /// Persisted in their own Keychain item, not with the rest (`encode`
    /// leaves them out): a corrupt deletion state never takes them along.
    var heldTransactions: [String: HeldTransaction] = [:]

    var isEmpty: Bool {
        withoutHeldTransactions.isEmptyWithoutHeldTransactions && heldTransactions.isEmpty
    }

    /// What the deletion-state item holds: all but the held transactions.
    var withoutHeldTransactions: DeletionState {
        var state = self
        state.heldTransactions = [:]
        return state
    }

    private var isEmptyWithoutHeldTransactions: Bool {
        marker == nil && receipts.isEmpty && !jsStateDropPending && !postResetSettlePending
            && postResetSettleGeneration == nil && postResetSettleTokenDigest == nil
    }

    /// Whether this state, as read, can be used. Anything else is corrupt
    /// (D14): an unknown version, a marker the flow cannot act on, a receipt
    /// with no request, a digest that is not one.
    var isValid: Bool {
        guard version == Self.currentVersion else { return false }
        if let marker, !marker.isValid { return false }
        guard receipts.allSatisfy(\.isValid) else { return false }
        if let digest = postResetSettleTokenDigest, !Self.isDigest(digest) { return false }
        return true
    }

    /// A fresh state in place of a corrupt one: nothing of it is kept, and
    /// the reset marker holds the device until the complete local reset ran.
    /// (The held transactions live in their own item and are not touched.)
    static func replacingCorruptState(at date: Date) -> DeletionState {
        DeletionState(marker: .resetForCorruptState(at: date))
    }

    // MARK: The owed settle

    /// The digest the settle compares (D15): SHA-256 of the token's
    /// lowercase RFC 4122 string, as lowercase hex.
    static func settleTokenDigest(_ token: UUID) -> String {
        SHA256.hash(data: Data(token.uuidString.lowercased().utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// A reset that owes the settle begins: a new generation, and the digest
    /// of the deleted signed-in user's token when there is one (an anonymous
    /// identity leaves a digest an earlier reset still owes its settle to).
    mutating func beginOwedSettle(tokenDigest: String?, at date: Date) {
        postResetSettleGeneration = UUID().uuidString
        if let tokenDigest {
            postResetSettleTokenDigest = tokenDigest
            postResetSettleTokenDigestAt = date
        }
    }

    /// The settle that started at `generation` completed: the flag and what
    /// it kept go, unless a reset began meanwhile.
    mutating func completeOwedSettle(startedAt generation: String?) {
        guard postResetSettleGeneration == generation else { return }
        postResetSettlePending = false
        postResetSettleGeneration = nil
        postResetSettleTokenDigest = nil
        postResetSettleTokenDigestAt = nil
    }

    /// Drop the digest once older than `maxAge` (or of unknown age); the
    /// settle then claims only untagged transactions.
    mutating func dropStaleSettleTokenDigest(now: Date, maxAge: TimeInterval) {
        guard postResetSettleTokenDigest != nil else { return }
        if let at = postResetSettleTokenDigestAt, now.timeIntervalSince(at) <= maxAge { return }
        postResetSettleTokenDigest = nil
        postResetSettleTokenDigestAt = nil
    }

    /// Hold each of `claims`, never replacing a hold already there (one held
    /// for a Restore stays held for it).
    mutating func holdClaims(_ claims: [String: HeldTransaction]) {
        for (id, reason) in claims where heldTransactions[id] == nil {
            heldTransactions[id] = reason
        }
    }

    /// Append `receipt`, keeping at most `maxReceipts` (the oldest go).
    mutating func addReceipt(_ receipt: DeletionReceipt) {
        receipts.append(receipt)
        if receipts.count > Self.maxReceipts {
            receipts.removeFirst(receipts.count - Self.maxReceipts)
        }
    }

    /// Drop receipts created more than `maxAge` before `now`.
    mutating func pruneReceipts(now: Date, maxAge: TimeInterval) {
        receipts.removeAll { now.timeIntervalSince($0.createdAt) > maxAge }
    }
}

/// Why an unfinished transaction is held (`DeletionState.heldTransactions`).
internal enum HeldTransaction: String, Codable, Sendable {
    /// Answered `subject_deleted` for the subject that was current: it is
    /// posted again under the current subject with `restore: true` by
    /// whichever path sees it next (the purchase itself, `Transaction.updates`,
    /// the retries, the settles), and finished once that post is recorded.
    case repost
    /// A consumable the backend holds for a deleted subject that this device
    /// may not claim on its own (the answer was for a subject that is not the
    /// current one, or a silent sync answered `unclaimed`): no automatic path
    /// posts or finishes it; `restorePurchases()` posts it with
    /// `restore: true` and finishes it once recorded.
    case awaitingRestore
}

extension DeletionState {
    enum CodingKeys: String, CodingKey {
        case version, marker, receipts, jsStateDropPending, jsStateDropPendingSince
        case postResetSettlePending, postResetSettleGeneration, postResetSettleTokenDigest
        case postResetSettleTokenDigestAt, heldTransactions
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? DeletionState.currentVersion
        marker = try c.decodeIfPresent(DeletionMarker.self, forKey: .marker)
        receipts = try c.decodeIfPresent([DeletionReceipt].self, forKey: .receipts) ?? []
        jsStateDropPending = try c.decodeIfPresent(Bool.self, forKey: .jsStateDropPending) ?? false
        jsStateDropPendingSince = try c.decodeIfPresent(Date.self, forKey: .jsStateDropPendingSince)
        postResetSettlePending = try c.decodeIfPresent(Bool.self, forKey: .postResetSettlePending) ?? false
        postResetSettleGeneration = try c.decodeIfPresent(String.self, forKey: .postResetSettleGeneration)
        postResetSettleTokenDigest = try c.decodeIfPresent(String.self, forKey: .postResetSettleTokenDigest)
        postResetSettleTokenDigestAt = try c.decodeIfPresent(Date.self, forKey: .postResetSettleTokenDigestAt)
        // Only an earlier build of this release kept them here (they are in
        // their own item now): read leniently, and moved by the store.
        let legacy = (try? c.decodeIfPresent([String: String].self, forKey: .heldTransactions)) ?? nil
        heldTransactions = legacy.map(Self.heldTransactions(from:)) ?? [:]
    }

    /// Everything but the held transactions, which have their own item.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encodeIfPresent(marker, forKey: .marker)
        try c.encode(receipts, forKey: .receipts)
        try c.encode(jsStateDropPending, forKey: .jsStateDropPending)
        try c.encodeIfPresent(jsStateDropPendingSince, forKey: .jsStateDropPendingSince)
        try c.encode(postResetSettlePending, forKey: .postResetSettlePending)
        try c.encodeIfPresent(postResetSettleGeneration, forKey: .postResetSettleGeneration)
        try c.encodeIfPresent(postResetSettleTokenDigest, forKey: .postResetSettleTokenDigest)
        try c.encodeIfPresent(postResetSettleTokenDigestAt, forKey: .postResetSettleTokenDigestAt)
    }

    // MARK: The held-transactions item

    /// The held-transactions item's content: a JSON object of transaction id
    /// to reason.
    static func encodeHeldTransactions(_ held: [String: HeldTransaction]) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(held.mapValues(\.rawValue))
    }

    /// Read leniently: a reason this build does not know (a later build's)
    /// is skipped, never a reason to drop the rest. nil when the bytes are
    /// not such an object.
    static func decodeHeldTransactions(_ data: Data) -> [String: HeldTransaction]? {
        guard let raw = try? JSONDecoder().decode([String: String].self, from: data) else { return nil }
        return heldTransactions(from: raw)
    }

    private static func heldTransactions(from raw: [String: String]) -> [String: HeldTransaction] {
        raw.compactMapValues(HeldTransaction.init(rawValue:))
    }
}

// MARK: - Backing store

/// What a read of the persisted state found.
internal enum DeletionSecureRead: Equatable {
    case found(Data)
    /// There is no item: no deletion state on this device.
    case notFound
    /// The item could not be read (the Keychain before the first unlock
    /// after a reboot answers `errSecInteractionNotAllowed`). Not the same as
    /// "no state": a marker may exist.
    case unavailable(OSStatus)
}

/// Where the state is persisted. Production: the Keychain. Tests: memory.
internal protocol DeletionSecureStore: AnyObject {
    func read() -> DeletionSecureRead
    @discardableResult func write(_ data: Data?) -> Bool
    /// The item beside this one that holds the held transactions (the same
    /// service and attributes, its own account): a corrupt deletion state
    /// never takes them along.
    var heldTransactionsItem: DeletionSecureStore { get }
}

/// The Keychain item: the DeviceID's service, its own account.
internal final class KeychainDeletionSecureStore: DeletionSecureStore {
    static let defaultAccount = "deletion-state"
    static let heldTransactionsAccount = "deletion-held-transactions"

    let service: String
    let account: String

    init(service: String = DeviceID.productionService, account: String = KeychainDeletionSecureStore.defaultAccount) {
        self.service = service
        self.account = account
    }

    var heldTransactionsItem: DeletionSecureStore {
        KeychainDeletionSecureStore(
            service: service,
            account: account == Self.defaultAccount ? Self.heldTransactionsAccount : account + "-held-transactions"
        )
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
    }

    func read() -> DeletionSecureRead {
        var query = baseQuery
        query[kSecReturnData as String] = kCFBooleanTrue as Any
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { return .unavailable(errSecDecode) }
            return .found(data)
        case errSecItemNotFound:
            return .notFound
        default:
            return .unavailable(status)
        }
    }

    @discardableResult
    func write(_ data: Data?) -> Bool {
        guard let data else {
            let status = SecItemDelete(baseQuery as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        // Update in place when the item exists, so there is no moment with no
        // item at all (a delete-then-add interrupted in between would lose
        // the marker).
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(baseQuery as CFDictionary, update as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var add = baseQuery
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }
}

/// A store in memory. The default in the headless crash probe (which has no
/// Keychain, see `DeviceID.overrideEnvVar`) and in tests, which keep one
/// instance across a simulated container wipe the way the Keychain would.
internal final class InMemoryDeletionSecureStore: DeletionSecureStore {
    private let lock = NSLock()
    private var data: Data?
    private var held: InMemoryDeletionSecureStore?
    private(set) var writeCount = 0

    init(data: Data? = nil) { self.data = data }

    /// Kept with this store, as the Keychain keeps both items.
    var heldTransactionsItem: DeletionSecureStore {
        lock.lock(); defer { lock.unlock() }
        if let held { return held }
        let created = InMemoryDeletionSecureStore()
        held = created
        return created
    }

    func read() -> DeletionSecureRead {
        lock.lock(); defer { lock.unlock() }
        return data.map { .found($0) } ?? .notFound
    }

    @discardableResult
    func write(_ data: Data?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        self.data = data
        writeCount += 1
        return true
    }
}

// MARK: - The store

/// The process-wide view of `DeletionState`, read through a cache that every
/// write refreshes.
///
/// A read that fails (the Keychain before the first unlock after a reboot) is
/// never taken as "no state": nothing is cached, `holdsTraffic` answers true
/// (fail closed: a marker may exist), writes are refused so they cannot
/// overwrite the stored marker and receipts, and the next access reads again
/// (at most once a second, and at once when protected data becomes
/// available). `onBecameReadable` runs once the state is known again, so the
/// configure-time work that had to wait can run.
///
/// A read that succeeds but finds a corrupt state is not "no state" either:
/// the state is replaced at once by a fresh one holding a reset marker, and
/// the complete local reset follows (`replaceCorruptLocked`, D14).
internal final class DeletionStore: @unchecked Sendable {

    static let shared = DeletionStore(backing: DeletionStore.defaultBacking())

    private static func defaultBacking() -> DeletionSecureStore {
        if DeviceID.injected != nil {
            return InMemoryDeletionSecureStore()
        }
        return KeychainDeletionSecureStore()
    }

    /// The shortest wait between two reads while the state is unreadable.
    static let unreadableRetryInterval: TimeInterval = 1

    private let lock = NSRecursiveLock()
    private var backing: DeletionSecureStore
    /// The held transactions' own item (`backing.heldTransactionsItem`).
    private var heldBacking: DeletionSecureStore
    private var cached: DeletionState?
    private var lastFailedReadAt: Date?
    /// A read failed since the state was last known.
    private var readFailed = false
    private var unreadableNoticeInstalled = false
    private var _onBecameReadable: (@Sendable () -> Void)?

    init(backing: DeletionSecureStore) {
        self.backing = backing
        self.heldBacking = backing.heldTransactionsItem
    }

    /// The current state (loaded on first use). While the persisted state
    /// cannot be read this is an empty state that is never cached or written
    /// back; ask `isReadable` (or `holdsTraffic`, which fails closed).
    var state: DeletionState {
        lock.lock(); defer { lock.unlock() }
        return loadedLocked() ?? DeletionState()
    }

    /// Whether the persisted state could be read (it may be read again now).
    var isReadable: Bool {
        lock.lock(); defer { lock.unlock() }
        return loadedLocked() != nil
    }

    var marker: DeletionMarker? { state.marker }

    /// Quiet mode: a marker in phase `quiet` or `acked`, or a state that
    /// cannot be read (a marker may exist). Every sender asks this before
    /// sending; only the deletion request itself goes through.
    var holdsTraffic: Bool {
        lock.lock(); defer { lock.unlock() }
        guard let state = loadedLocked() else { return true }
        return state.marker != nil
    }

    /// Run once the state could be read after reads had failed.
    var onBecameReadable: (@Sendable () -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onBecameReadable }
        set { lock.lock(); _onBecameReadable = newValue; lock.unlock() }
    }

    /// Change the state and persist it synchronously. Returns the new state.
    /// While the persisted state cannot be read the change is applied to an
    /// empty copy and NOT persisted (it would overwrite the real state).
    @discardableResult
    func update(_ change: (inout DeletionState) -> Void) -> DeletionState {
        updateReturning { state -> DeletionState in
            change(&state)
            return state
        }
    }

    /// Read-modify-write that also returns a value computed under the lock.
    func updateReturning<T>(_ change: (inout DeletionState) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        guard var next = loadedLocked() else {
            SKLog.warn(
                "The account deletion state cannot be read yet (device locked since reboot?); not written.",
                category: "identity"
            )
            var scratch = DeletionState()
            return change(&scratch)
        }
        let value = change(&next)
        persistLocked(next)
        return value
    }

    /// The cached state, or the persisted one read now; nil while it cannot
    /// be read.
    private func loadedLocked() -> DeletionState? {
        if let cached { return cached }
        if let last = lastFailedReadAt, Date().timeIntervalSince(last) < Self.unreadableRetryInterval {
            return nil
        }
        let read = backing.read()
        let heldRead = heldBacking.read()
        for case .unavailable(let status) in [read, heldRead] {
            // Either item unknown is the state unknown: quiet, the
            // extension's flag too, until a read succeeds and rewrites it.
            lastFailedReadAt = Date()
            readFailed = true
            installUnreadableNoticeLocked()
            SKLog.warn("The account deletion state could not be read (OSStatus \(status)).", category: "identity")
            DeletionQuietFlag.write(quiet: true)
            return nil
        }
        var loaded: DeletionState
        switch read {
        case .found(let data):
            if let decoded = Self.decode(data), decoded.isValid {
                loaded = decoded
            } else {
                loaded = replaceCorruptLocked(byteCount: data.count)
            }
        case .notFound, .unavailable:
            loaded = DeletionState()
        }
        let legacyHeld = loaded.heldTransactions
        loaded.heldTransactions = heldTransactionsLocked(heldRead)
        if !legacyHeld.isEmpty {
            // Kept in the deletion state by an earlier build of this release:
            // moved to their own item.
            loaded.holdClaims(legacyHeld)
            writeHeldTransactionsLocked(loaded.heldTransactions)
            writeStateLocked(loaded)
        }
        cached = loaded
        lastFailedReadAt = nil
        DeletionQuietFlag.write(quiet: loaded.marker != nil)
        if readFailed {
            readFailed = false
            if let callback = _onBecameReadable {
                DispatchQueue.global(qos: .utility).async { callback() }
            }
        }
        return loaded
    }

    /// The item read but is corrupt (D14). It is never taken as "no state"
    /// (a marker may have been in it) nor kept (it could hold the device for
    /// ever): it is replaced now, in one write, by a fresh state holding only
    /// a reset marker (the held claims are in their own item, kept), so quiet
    /// mode holds every sender
    /// until the complete local reset ran (at configure, natively; through
    /// the host's `finishDeletion()` or the native fallback with
    /// `hostManagedReset`), and the device runs normally after it.
    private func replaceCorruptLocked(byteCount: Int) -> DeletionState {
        SKLog.warn(
            "The account deletion state is corrupt (\(byteCount) bytes that do not decode as a valid state); "
                + "the device is reset to a new identity and the state starts afresh.",
            category: "identity"
        )
        let fresh = DeletionState.replacingCorruptState(at: Date())
        if let data = Self.encode(fresh), backing.write(data) { return fresh }
        // This process still resets; a later one reads the corrupt item
        // again and resets once more.
        SKLog.error("Could not replace the corrupt account deletion state", category: "identity")
        return fresh
    }

    /// The held transactions as their item read. One that does not parse
    /// holds nothing this build can use: it is removed (there is no identity
    /// in it, so no reset follows).
    private func heldTransactionsLocked(_ read: DeletionSecureRead) -> [String: HeldTransaction] {
        guard case .found(let data) = read else { return [:] }
        if let held = DeletionState.decodeHeldTransactions(data) { return held }
        SKLog.warn(
            "The held purchase claims item is corrupt (\(data.count) bytes); it is removed.",
            category: "identity"
        )
        heldBacking.write(nil)
        return [:]
    }

    /// Read again as soon as protected data becomes available (the first
    /// unlock), not only on the next access.
    private func installUnreadableNoticeLocked() {
        guard !unreadableNoticeInstalled else { return }
        unreadableNoticeInstalled = true
        NotificationCenter.default.addObserver(
            forName: SKCrashReporting.protectedDataAvailableNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            self.lastFailedReadAt = nil
            _ = self.loadedLocked()
            self.lock.unlock()
        }
    }

    /// Two items, so a change to both is two writes, and a kill can fall
    /// between them. The held claims are written first: a reset's phase-1
    /// write holds the rotated subject's pending posts as claims in the same
    /// change that writes its marker, and a marker persisted without them
    /// would finish at the next launch with the claims lost (a redelivered
    /// consumable posted plainly, recorded uncredited and finished). Claims
    /// persisted without their marker are harmless: the identity has not
    /// rotated, so their next post is a claim under the still-current
    /// subject, which the server answers `subject_deleted`, and the reset
    /// follows. No change removes a hold while it writes anything else.
    private func persistLocked(_ next: DeletionState) {
        guard next != cached else { return }
        let previous = cached
        cached = next
        let wasQuiet = previous?.marker != nil
        if wasQuiet != (next.marker != nil) { DeletionQuietFlag.write(quiet: next.marker != nil) }
        if previous?.heldTransactions != next.heldTransactions { writeHeldTransactionsLocked(next.heldTransactions) }
        if previous?.withoutHeldTransactions != next.withoutHeldTransactions { writeStateLocked(next) }
    }

    /// The deletion-state item: all of `state` but the held transactions;
    /// removed when that is empty.
    private func writeStateLocked(_ state: DeletionState) {
        let stored = state.withoutHeldTransactions
        if stored.isEmpty {
            backing.write(nil)
        } else if let data = Self.encode(stored) {
            if !backing.write(data) {
                SKLog.error("Could not persist the account deletion state", category: "identity")
            }
        }
    }

    /// The held-transactions item; removed when there are none.
    private func writeHeldTransactionsLocked(_ held: [String: HeldTransaction]) {
        if held.isEmpty {
            heldBacking.write(nil)
        } else if let data = DeletionState.encodeHeldTransactions(held) {
            if !heldBacking.write(data) {
                SKLog.error("Could not persist the held purchase claims", category: "identity")
            }
        }
    }

    private static func encode(_ state: DeletionState) -> Data? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(state)
    }

    private static func decode(_ data: Data) -> DeletionState? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try? decoder.decode(DeletionState.self, from: data)
    }

    /// Write the extension's quiet flag from the state as it is now: quiet
    /// while the state cannot be read (a marker may exist).
    func mirrorQuietFlag() {
        lock.lock(); defer { lock.unlock() }
        guard let state = loadedLocked() else {
            DeletionQuietFlag.write(quiet: true)
            return
        }
        DeletionQuietFlag.write(quiet: state.marker != nil)
    }

    // MARK: Held transactions

    /// Why the unfinished transaction `id` is held, if it is.
    func heldTransaction(_ id: String) -> HeldTransaction? {
        state.heldTransactions[id]
    }

    /// Hold `id` (or change why), persisted at once.
    func hold(_ id: String, _ reason: HeldTransaction) {
        update { $0.heldTransactions[id] = reason }
    }

    /// The transaction `id` was recorded with `restore: true` and finished.
    func release(_ id: String) {
        update { _ = $0.heldTransactions.removeValue(forKey: id) }
    }

    // MARK: Test seams

    /// Swap the backing store (and drop the cache). Tests use an in-memory
    /// store so nothing reaches the real Keychain.
    internal func _setBackingForTesting(_ backing: DeletionSecureStore) {
        lock.lock(); defer { lock.unlock() }
        self.backing = backing
        heldBacking = backing.heldTransactionsItem
        cached = nil
        lastFailedReadAt = nil
        readFailed = false
    }

    /// Forget the cache, as a new process would: the next read loads the
    /// backing store again.
    internal func _dropCacheForTesting() {
        lock.lock(); defer { lock.unlock() }
        cached = nil
        lastFailedReadAt = nil
    }

    /// Let the next access read the backing store at once, as the
    /// protected-data notice does.
    internal func _retryReadNowForTesting() {
        lock.lock(); defer { lock.unlock() }
        lastFailedReadAt = nil
    }
}

// MARK: - Quiet mode

/// Quiet mode, as the senders see it (spec §12.4): while a marker exists,
/// every backend request but the deletion request is held.
internal enum DeletionHold {
    static let deletionPath = "/api/sdk/users/delete"

    /// Whether a marker holds the device now.
    static var isActive: Bool { DeletionStore.shared.holdsTraffic }

    /// Whether a request to `path` must be held now.
    static func holds(path: String) -> Bool {
        !path.hasSuffix(deletionPath) && isActive
    }

    /// What a held explicit call throws: `deletion_pending`, retryable.
    static var heldError: SwissKnife.Identity.DeletionError { .pending() }
}

extension Error {
    /// The request was never sent: the host's `NetworkAccess` gate blocked it,
    /// or a deletion in flight held it. Nothing reached the backend, so there
    /// is nothing to retry on a timer and nothing for the backoff window; the
    /// gate reopening, or the deletion ending, sends it again.
    internal var wasHeldBeforeSending: Bool {
        if self is SwissKnife.Identity.DeletionError { return true }
        return (self as? PurchasesError)?.isBlockedByHostNetworkAccess == true
    }
}
