import Foundation

@main
struct MainActivityTests {
    static func main() {
        var history = MainActivityHistory(capacity: 3)
        history.append(name: "before", start: 1, end: 2, cpuMS: 1)
        history.append(name: "foreground.pid", start: 3, end: 7, cpuMS: 0.1)
        history.append(name: "after", start: 9, end: 10, cpuMS: 2)
        let overlap = history.overlapping(start: 5, end: 8)
        precondition(overlap.count == 1 && overlap[0].name == "foreground.pid")
        precondition(overlap[0].overlap(start: 5, end: 8) == 2)
        // Nested spans describe the same time; they must remain separate evidence.
        history.append(name: "parent", start: 3, end: 8, cpuMS: 0.2)
        precondition(history.overlapping(start: 1, end: 2).isEmpty)
        precondition(history.overlapping(start: 5, end: 8).count == 2)
        precondition(history.overlapping(start: 8, end: 9).isEmpty)
        // The dispatch closure can start before async() returns to the worker.
        let handoff = MainDeliveryStamp()
        precondition(handoff.returnedAt == nil)
        handoff.recordReturn(at: 12)
        precondition(handoff.returnedAt == 12)
        print("Main activity tests passed")
    }
}
