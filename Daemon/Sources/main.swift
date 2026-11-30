import CornCore
import Foundation
import os

/// Stage 0 placeholder for `corn-controld`, the root daemon.
/// Stage 1 adds the config store, XPC listener, schedule engine and lock logic.
let log = Logger(subsystem: "pl.mateusz.corncontrol", category: "daemon")
log.info("corn-controld started (stage 0 stub)")
dispatchMain()
