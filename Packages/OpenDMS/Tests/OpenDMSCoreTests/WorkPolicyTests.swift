import OpenDMSCore
import Testing

@Test(arguments: [false, true], [false, true])
func waitsOnlyIfTheUserDidNotAsk(lowPowerMode: Bool, isHot: Bool) {
    let conditions = MachineConditions(lowPowerMode: lowPowerMode, isHot: isHot)
    #expect(WorkPolicy.mayWork(conditions, userAskedNow: false) == (!lowPowerMode && !isHot))
    #expect(WorkPolicy.mayWork(conditions, userAskedNow: true))
}

@Test(arguments: [(0, 1), (1, 1), (2, 5), (3, 30), (4, 60), (5, 60), (1000, 60)])
func waitsLongerAfterEachFailure(failures: Int, minutes: Int) {
    #expect(RetrySchedule.delay(afterFailures: failures) == .seconds(minutes * 60))
}
