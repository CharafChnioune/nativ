import Foundation

extension NativNotification {
    static func scheduledTaskCompletion(
        routine: Routine,
        run: RoutineRun
    ) -> NativNotification {
        let metadata = run.sessionID.map {
            ["sessionID": $0.uuidString]
        } ?? [:]

        return NativNotification(
            identifier: run.id,
            title: run.status == .failed
                ? String(localized: "Your scheduled task failed")
                : String(localized: "Your scheduled task completed"),
            body: routine.name.isEmpty ? String(localized: "Scheduled task") : routine.name,
            metadata: metadata
        )
    }
}
