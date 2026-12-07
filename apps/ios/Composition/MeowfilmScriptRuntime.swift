import Foundation
import NodeMobile
import MeowDebug
import MeowRuntime

/// The App's single embedded Node Mobile runtime. Node starts at most once per
/// process. App startup requests Cat restoration through its shared session;
/// merely starting the host does not execute music scripts.
enum MeowfilmScriptRuntime {
    private static let supervisor = RuntimeEmbeddedSupervisor(
        payload: {
            guard let resources = Bundle.main.resourceURL else { throw RuntimeLaunchError.payloadUnavailable }
            return try RuntimePayload(root: resources.appendingPathComponent("Runtime", isDirectory: true))
        },
        start: { arguments in
            RuntimeEmbeddedLauncher.withCArguments(arguments) { count, argv in node_start(count, argv) }
        }
    )

    static func launcher(dataRoot: URL, debugHandshake: DebugNodeHandshake? = nil) -> RuntimeEmbeddedLauncher {
        RuntimeEmbeddedLauncher(
            supervisor: supervisor,
            dataDirectory: dataRoot,
            debugHandshake: debugHandshake
        )
    }
}
