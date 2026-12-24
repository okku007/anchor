/// Appends to a bounded log, keeping the newest entries.
///
/// Bounded because the app can be up for days and every announcement allocates. Newest
/// rather than oldest, because the question a log answers is always "what just
/// happened" - the first minute of a week-old session explains nothing.
public func capped(_ log: [SessionMessage],
                   adding: [SessionMessage],
                   limit: Int) -> [SessionMessage] {
    guard !adding.isEmpty else { return log }
    let combined = log + adding
    guard combined.count > limit else { return combined }
    return Array(combined.suffix(limit))
}
