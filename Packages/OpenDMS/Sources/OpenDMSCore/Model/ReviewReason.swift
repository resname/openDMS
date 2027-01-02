/// Why a document waits for the user.
///
/// `returnedByUndo` also stands for other documents that the user has dealt with already: one that was put
/// back into the inbox by hand, one that was left there and edited since, and one that the user wanted to
/// file, but that could not be moved.
///
/// The app must not show the pages of a document that is `damaged`: it can be one that has ended the app each
/// time when PDFKit or ImageIO opened it.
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
    /// Date, sender and year could not be compared with the text. A word or a line in it is much longer than in
    /// any letter, or it took too long.
    case checksIncomplete
    /// The system could not read the text, also not after several attempts.
    case recognitionFailed
    /// The app or the model ended several times while it worked on this document.
    case processingInterrupted
    /// Something failed several times that the app does not know. The text names the error for a
    /// report, and never the content or the name of the document.
    case unexpectedError(String)
    /// It would have been filed alone, but the folder is missing, or the user has to confirm it first.
    case folderUnavailable(FolderID)
    /// It would have been filed alone, but an earlier move was interrupted and is not settled yet.
    case otherMoveUnfinished
}

extension ReviewReason {
    /// True if nothing that is read in the document can settle it. However often the document is
    /// processed again, it is never filed without the user.
    var isForTheUserAlone: Bool {
        switch self {
        case .returnedByUndo, .foundAtOldPlace, .fileReplaced, .bothCopiesFound: true
        default: false
        }
    }
}
