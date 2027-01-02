import Foundation

/// Shared service handle for local and cloud tools (actors are Sendable).
struct DriveToolServices: Sendable {
    let io: DriveIOActor
    let indexer: DriveIndexer
    let bundleQueue: BundleHandoffQueue

    var dispatcher: DriveToolDispatcher {
        DriveToolDispatcher(services: self)
    }
}
