import CryptoKit
import Foundation
import Security

/// One process-wide operation slot. It is intentionally UI/operation metadata,
/// not the cross-process restore lease; the lease remains authoritative for
/// child-process exclusion.
@MainActor
final class ActiveOperationCoordinator: ObservableObject {
    enum OperationKind: String, Equatable, Sendable {
        case standardRestore
        case t2OnlineRevive
        case t2OnlineRestore
        case deepDiagnosis
    }

    struct SessionSnapshot: Equatable, Sendable {
        let id: UUID
        let kind: OperationKind
        let saltedECIDFingerprint: String
        let cpid: UInt32
        let bdid: UInt32
        let payload: RestorePayload
        let portDescription: String
        let startedAt: Date
    }

    static let shared = ActiveOperationCoordinator()

    @Published private(set) var snapshot: SessionSnapshot?
    private var sessions: [UUID: SessionSnapshot] = [:]
    @Published private(set) var childCount = 0
    private var salt: Data = ActiveOperationCoordinator.makeSalt()
    private let sleepAssertion = RestoreSleepAssertion()

    var isBusy: Bool { !sessions.isEmpty }

    @discardableResult
    func begin(
        kind: OperationKind,
        ecidCanonicalHex: String,
        cpid: UInt32,
        bdid: UInt32,
        payload: RestorePayload,
        portDescription: String,
        now: Date = Date()
    ) -> SessionSnapshot? {
        guard sessions.count < 2,
              sessions.values.contains(where: { $0.saltedECIDFingerprint ==
                  (DeepRestoreIdentity.fingerprint(salt: salt, ecidCanonicalHex: ecidCanonicalHex) ?? "") }) == false,
              let fingerprint = DeepRestoreIdentity.fingerprint(
                  salt: salt,
                  ecidCanonicalHex: ecidCanonicalHex) else { return nil }
        let value = SessionSnapshot(
            id: UUID(),
            kind: kind,
            saltedECIDFingerprint: fingerprint,
            cpid: cpid,
            bdid: bdid,
            payload: payload,
            portDescription: portDescription,
            startedAt: now)
        sessions[value.id] = value
        snapshot = value
        _ = sleepAssertion.begin(sessionID: value.id)
        RestoreAlertSounds.shared.beginSession()
        return value
    }

    func end(id: UUID? = nil) {
        if let id {
            guard let removed = sessions.removeValue(forKey: id) else { return }
            _ = sleepAssertion.end(sessionID: removed.id)
        } else {
            for value in sessions.values {
                _ = sleepAssertion.end(sessionID: value.id)
            }
            sessions.removeAll()
        }
        childCount = max(0, sessions.count - 1)
        snapshot = sessions.values.sorted { $0.startedAt < $1.startedAt }.last
    }

    /// R9A keeps one immutable parent session. The legacy A/B secondary
    /// restore is admitted as a child of that same session, never as a second
    /// coordinator slot.
    func beginChild(parentID: UUID) -> Bool {
        guard sessions[parentID] != nil else { return false }
        childCount += 1
        return true
    }

    func endChild() {
        childCount = max(0, childCount - 1)
    }

    func matches(
        _ expected: SessionSnapshot,
        ecidCanonicalHex: String
    ) -> Bool {
        guard let current = sessions[expected.id],
              let fingerprint = DeepRestoreIdentity.fingerprint(
                  salt: salt,
                  ecidCanonicalHex: ecidCanonicalHex) else { return false }
        return current.saltedECIDFingerprint == fingerprint
    }

    /// Explicit pre-spawn TOCTOU check for the immutable snapshot.
    func matchesForLaunch(
        _ expected: SessionSnapshot,
        ecidCanonicalHex: String,
        cpid: UInt32,
        bdid: UInt32,
        payload: RestorePayload,
        portDescription: String
    ) -> Bool {
        guard let current = sessions[expected.id] else {
            return false
        }
        return current.cpid == cpid
            && current.bdid == bdid
            && current.payload == payload
            && current.portDescription == portDescription
            && matches(expected, ecidCanonicalHex: ecidCanonicalHex)
    }

    func resetForTesting() {
        _ = sleepAssertion.endAll()
        sessions.removeAll()
        snapshot = nil
        childCount = 0
        salt = Self.makeSalt()
    }

    private static func makeSalt() -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            return Data(UUID().uuidString.utf8.prefix(16))
        }
        return Data(bytes)
    }
}
