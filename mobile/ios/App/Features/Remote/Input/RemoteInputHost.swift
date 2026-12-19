import UIKit

/// The session screen as the input tools see it. Tool entry points in
/// `RemoteToolEntry+Pointer.swift` / `+Macros.swift` reach the stage through
/// this instead of the concrete view controller.
@MainActor
protocol RemoteInputHost: AnyObject {
    var inputController: RemoteInputController? { get }
}
