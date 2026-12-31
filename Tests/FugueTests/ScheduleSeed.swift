import Foundation
@testable import Fugue

/// Writes scheduled tasks and runs into `defaults` as an earlier version of the app kept them, for
/// a coordinator made with those defaults to find.
func seedAppSchedules(_ tasks: [FeishuScheduledTask], runs: [FeishuScheduleRunRecord] = [], in defaults: UserDefaults) throws {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    defaults.set(try encoder.encode(tasks), forKey: FeishuScheduleStore.tasksDefaultsKey)
    defaults.set(try encoder.encode(runs), forKey: FeishuScheduleStore.runsDefaultsKey)
}
