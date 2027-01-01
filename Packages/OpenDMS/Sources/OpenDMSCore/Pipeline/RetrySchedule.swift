/// How long to wait after something failed: 1, 5 and 30 minutes, then always an hour.
public enum RetrySchedule {
    /// - Parameter count: How often it failed in a row, this time included.
    public static func delay(afterFailures count: Int) -> Duration {
        let minutes = switch count {
        case ...1: 1
        case 2: 5
        case 3: 30
        default: 60
        }
        return .seconds(minutes * 60)
    }
}
