import CGtk
import CornCore
import CornSocket
import CornWindow
import Foundation

// `corn-control`: the Linux window for blocks and locks. One instance per session (GApplication's unique name on the
// session bus): a second launch raises the window of the first. `--dev DIR` reaches a dev daemon, as in `cornctl`.

let arguments = WindowArguments(CommandLine.arguments)
if let unknown = arguments.unknown.first {
    FileHandle.standardError.write(Data("corn-control: unknown argument \(unknown)\nusage: corn-control [--dev DIR]\n".utf8))
    exit(2)
}

/// The application ID: also the `.desktop` file's name and the icon's.
let applicationID = "pl.mateusz.corncontrol"

let link = DaemonLink(connection: SocketClient(path: arguments.socket, timeout: 5)) { work in onMain(work) }
var main: MainWindow?

let app = adw_application_new(applicationID, GApplicationFlags(rawValue: 0))!
on(app, "activate") {
    if main == nil {
        gtk_window_set_default_icon_name(applicationID)
        main = MainWindow(application: Ptr(app), link: link)
    }
    main?.present()
}
// GApplication would refuse `--dev`: it gets the program's name only.
var argv: [UnsafeMutablePointer<CChar>?] = [strdup(CommandLine.arguments.first ?? "corn-control"), nil]
let status = g_application_run(c(app), 1, &argv)
g_object_unref(c(app))
exit(status)
