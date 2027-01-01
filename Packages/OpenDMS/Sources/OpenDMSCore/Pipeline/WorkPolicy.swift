/// Whether documents may be processed now.
public enum WorkPolicy {
    /// - Parameter userAskedNow: "Process now" counts more than saving power.
    public static func mayWork(_ conditions: MachineConditions, userAskedNow: Bool) -> Bool {
        userAskedNow || !(conditions.lowPowerMode || conditions.isHot)
    }
}
