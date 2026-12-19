// What the Mac app tells the user when a relay call fails (DESIGN 12.1). Text that the relay sent (the `message` of an error reply) is never shown: it is the
// relay's choice of words, and a malicious relay could use the line to say anything. Only the error code selects one of our own sentences, and a code that is not
// one of the relay's documented ones gets the generic sentence. The sentences are the localization keys (the English text of each, as everywhere else).
import Foundation

public enum RelayErrorMessage {
    /// The relay's error codes (relay `ErrorCode`) and the sentence for each.
    static let relaySentences: [String: String] = [
        "bad_request": "The relay could not process the request.",
        "bad_envelope": "The relay refused the encrypted content.",
        "unknown_device": "The relay does not know this device.",
        "revoked": "This device has been revoked.",
        "bad_signature": "The request signature was not accepted.",
        "clock_skew": "This Mac's clock differs too much from the relay's. Check the system time.",
        "replay": "The relay refused a repeated request.",
        "bad_setup_secret": "The setup secret is not correct.",
        "not_owner": "Only an owner device can do this.",
        "not_holder": "This device is not the one polling right now.",
        "not_found": "The relay could not find what was asked for.",
        "already_initialized": "This relay is already set up.",
        "lease_held": "Another device is polling right now.",
        "not_best": "Another device is better suited to poll.",
        "lease_lost": "This device is no longer polling.",
        "stale_epoch": "The data is out of date. Try again in a moment.",
        "stale_seq": "The data is out of date. Try again in a moment.",
        "vault_conflict": "The vault key changed or is changing. Try again in a moment.",
        "version_conflict": "The versions do not match. Update WaitBoard.",
        "pairing_state": "This pairing link cannot be used right now.",
        "pairing_expired": "The pairing link has expired. Make a new one.",
        "payload_too_large": "The data to send is too large.",
        "protocol_unsupported": "The relay speaks a protocol version this app does not support.",
        "rate_limited": "Too many requests. Try again in a moment.",
        "unavailable": "The relay is not available right now.",
        "internal": "The relay reported an internal error.",
    ]
    /// Problems this device finds itself (no relay text involved).
    static let localSentences: [String: String] = [
        "unreachable": "Could not reach the relay.",
        "generic": "Something went wrong. Try again in a moment.",
        "rotation_pending": "A device left or was reported revoked and the vault key is not renewed yet. Confirm or wait, then try again.",
        "vault_behind": "This device is behind the relay's vault key. Try again in a moment.",
        "bad_link": "The pairing link is not valid for this relay.",
        "insecure_url": "The relay address must use https.",
        "stored_state": "The stored relay state cannot be used. Leave the relay and pair this device again.",
        "timed_out": "Timed out waiting for the relay.",
        "rejected": "The pairing was rejected.",
        "unattested": "The vault key did not come from a device this one trusts.",
        "cloud_not_offered": "This relay does not run a cloud agent.",
        "cloud_no_agent": "The relay has no cloud agent to turn off.",
        "cloud_token": "Enter a GitHub token of at most 512 characters.",
        "identity_untrusted": "The relay keys in the Keychain were not made by WaitBoard's background service, so they are not used. Run `waitboard-agent relay reset` in a terminal and set the relay up again.",
        "identity_leave_pending": "Leaving the relay did not finish removing the keys from this Mac. The background service keeps trying; set the relay up again once it has. If it does not finish, run `waitboard-agent relay reset` in a terminal first.",
        "identity_keychain_refused": "The Keychain refused to keep the relay keys on this Mac. Waiting does not help: check the login keychain in Keychain Access, then restart the background service.",
        "keychain_unavailable": "The Keychain is not available right now. Unlock it or sign in to this Mac's session; the background service tries again by itself.",
        "cloud_not_accepted": "Read and accept the statement before turning the cloud agent on.",
    ]

    /// Every sentence this type can return; both string tables must have all of them.
    public static var allKeys: [String] { Array(Set(relaySentences.values).union(localSentences.values)).sorted() }
    public static let genericKey = localSentences["generic"] ?? "Something went wrong. Try again in a moment."

    /// The localization key (English sentence) for `error`. Never derived from relay text except through the fixed list of codes.
    public static func key(for error: Error) -> String {
        func local(_ name: String) -> String { localSentences[name] ?? genericKey }
        switch error {
        case let e as RelayAPIError:
            switch e {
            case .unreachable: return local("unreachable")
            case .http(_, let code, _, _): return relaySentences[code] ?? genericKey
            }
        case let e as PairingError:
            switch e {
            case .rotationPending: return local("rotation_pending")
            case .vaultBehind: return local("vault_behind")
            case .badLink, .wrongRelay, .badClaim, .wrongPairing: return local("bad_link")
            case .insecureRelayURL: return local("insecure_url")
            case .approverNotOwner: return relaySentences["not_owner"] ?? genericKey
            default: return genericKey
            }
        case let e as EnrollmentError:
            switch e {
            case .legacyTrustRecord, .legacyReceiverRecord, .corruptTrustRecord, .trustRecordMismatch, .incompleteState: return local("stored_state")
            case .timedOut: return local("timed_out")
            case .rejected: return local("rejected")
            case .protocolUnsupported: return relaySentences["protocol_unsupported"] ?? genericKey
            case .alreadyInitialized: return relaySentences["already_initialized"] ?? genericKey
            default: return genericKey
            }
        case let e as CloudAgentError:
            switch e {
            case .notOwner: return relaySentences["not_owner"] ?? genericKey
            case .notAcknowledged: return local("cloud_not_accepted")
            case .emptyToken, .tokenTooLong: return local("cloud_token")
            case .insecureRelayURL: return local("insecure_url")
            case .notOffered: return local("cloud_not_offered")
            case .agentNotFound: return local("cloud_no_agent")
            }
        case IdentityStoreError.keychainRefused: return local("identity_keychain_refused")
        case IdentityStoreError.leavePending: return local("identity_leave_pending")
        case IdentityStoreError.untrusted: return local("identity_untrusted")
        case is IdentityStoreError: return local("keychain_unavailable")
        case is VaultError: return local("unattested")
        default: return genericKey
        }
    }
}
