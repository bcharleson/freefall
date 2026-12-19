/// A request always gets words back on screen. The model replies with `say` or
/// `answer`; when it only wrote `done "Opened Safari"`, that summary is the reply.
public struct ReplyTracker: Equatable, Sendable {
    private var task: String?
    private var replied = false

    public init() {}

    /// Something was said or answered on screen.
    public mutating func said() { replied = true }

    /// A task changed state: the summary to show, when it ended without a word.
    public mutating func update(_ t: TaskUpdated) -> String? {
        if t.state == "active" {
            if task != t.task_id { (task, replied) = (t.task_id, false) }
            return nil
        }
        guard task == t.task_id else { return nil }
        task = nil
        guard t.state == "done", t.startedByUser, !replied, let summary = t.notes?.last,
              !summary.isEmpty, summary != "done", summary != "asked", !summary.hasPrefix("instant: ") else { return nil }
        return summary
    }
}
