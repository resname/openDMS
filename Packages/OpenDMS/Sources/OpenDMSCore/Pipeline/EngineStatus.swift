/// What the engine does, for the menu bar.
public enum EngineStatus: Equatable, Sendable {
    /// Nothing to do. What the user has to know or decide is in `Engine.notices`.
    case idle
    case working(DocumentID)
    /// Documents wait until the Mac has more power, has cooled down or has free memory.
    case waitingForConditions
    case modelProblem(ClassifierProblem)
    /// Library or inbox is not there or cannot be read. Everything waits.
    case accessLost
    /// The disk with the database is full. Everything waits.
    case diskFull
    /// The database cannot be used now. Everything waits.
    case databaseUnavailable
    /// The engine has stopped. The app offers to build a new index.
    case databaseDamaged
}
