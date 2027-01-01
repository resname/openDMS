/// Why a document waits for the user.
public enum ReviewReason: Codable, Hashable, Sendable {
    case needsConfirmation, noFolderFits, tooLittleText, dateMissing, dateInFuture, dateNotInText
    case senderMissing, senderNotInText, yearMissing, yearNotInText
    case contradictsPastFiling(usualFolder: FolderID), duplicate(of: DocumentID), iCloudConflict, invalidAnswer
    case damaged, passwordProtected, modelRefused, returnedByUndo, bothCopiesFound, exclusiveMoveUnsupported, moveFailed
    /// After a restart of the Mac, the file was where it had been before its last move or moves.
    case foundAtOldPlace
    /// After a crash, another file was where the document should be, and the original is gone. The
    /// document still has the file ID, size and checksum of the original.
    case fileReplaced
    /// The date is in the text, but may be another one than the date of issue.
    case dateDoubtful
    /// The sender is only a general word, such as `Personalabteilung`.
    case senderDoubtful
    /// The text names several years, or none clearly.
    case yearDoubtful
    /// Nothing is wrong, but the user has not yet decided often enough about this sender and type.
    case firstOfItsKind
    /// Even half of the usual excerpt was too long for the model.
    case textTooLong
    /// A part of a page could not be read.
    case textIncomplete
}
