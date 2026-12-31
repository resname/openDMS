/// Why a document waits for the user.
public enum ReviewReason: Codable, Hashable, Sendable {
    case needsConfirmation, noFolderFits, tooLittleText, dateMissing, dateInFuture, dateNotInText
    case senderMissing, senderNotInText, yearMissing, yearNotInText
    case contradictsPastFiling(usualFolder: FolderID), duplicate(of: DocumentID), iCloudConflict, invalidAnswer
    case damaged, passwordProtected, modelRefused, returnedByUndo, bothCopiesFound, exclusiveMoveUnsupported, moveFailed
    /// After a restart of the Mac, the file was where it had been before its last move or moves.
    case foundAtOldPlace
}
