extension ControllerOperationsContract {
    private static let operationsByName: [String: ControllerOperation] =
        Dictionary(uniqueKeysWithValues: operations.map { ($0.name, $0) })

    /// The table entry for an exact, case-sensitive operation name.
    public static func operation(named name: String) -> ControllerOperation? {
        operationsByName[name]
    }

    /// The scope a request needs. Nil for `confirmation.issue` and transfer
    /// handles, whose scope comes from their target, and for a `kind` value
    /// outside the table.
    public static func scope(of operation: ControllerOperation, kind: String? = nil) -> String? {
        if let scope = operation.scope { return scope }
        guard let kind else { return nil }
        return kindScopes[operation.name]?[kind]
    }
}
