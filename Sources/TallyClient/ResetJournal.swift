import Foundation

/// A request for a banked reset. The machine that spends the credit is the one that remembers the operation, so an
/// attempt is only ever repeated there, under its first ID.
public struct ResetAttempt: Codable, Equatable, Sendable {
    public let operationId: UUID
    public let machineId: Machine.ID
    public let subscriptionId: Subscription.ID
    public let creditId: ResetCredit.ID
    /// The machine whose server passed the request on.
    let askedThrough: Machine.ID?
}

/// Requests for resets that got no answer, kept on disk so that a crash or a lost connection never turns a retry into a
/// second reset.
struct ResetJournal {
    let file: URL
    private(set) var attempts: [Subscription.ID: ResetAttempt]

    init(file: URL) throws {
        self.file = file
        do {
            attempts = try JSONDecoder().decode([Subscription.ID: ResetAttempt].self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile {
            attempts = [:]
        } catch {
            throw TallyError(.storage, "Tally cannot read its record of earlier resets at \(file.path(percentEncoded: false)), so it will not use another one.")
        }
    }

    /// Returns only after the change is on disk, and changes nothing when it cannot be written.
    mutating func set(_ attempt: ResetAttempt?, for subscription: Subscription.ID) throws {
        var updated = attempts
        updated[subscription] = attempt
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(updated).write(to: file, options: .atomic)
        } catch {
            throw TallyError(.storage, "Tally could not save the reset request, so it did not send it. \(error.localizedDescription)")
        }
        attempts = updated
    }
}

extension TallyError {
    /// Whether this answer proves that no request with the attempt's ID spent a credit.
    func rulesOut(retry: Bool) -> Bool {
        if retry {
            // The machine looks the ID up before it answers with one of these, so the earlier request never arrived.
            return [.resetBlocked, .resetConflict, .credentialsExpired, .notFound].contains(code)
        }
        // An error that a proxy made proves nothing.
        return code == .machineOffline || status.map { 400..<500 ~= $0 } == true && code != .unexpected
    }
}
