/// What speaks for doing less work on this Mac.
public struct MachineConditions: Equatable, Sendable {
    public var lowPowerMode: Bool
    public var isHot: Bool

    public init(lowPowerMode: Bool, isHot: Bool) {
        self.lowPowerMode = lowPowerMode
        self.isHot = isHot
    }
}
