import Darwin
import Foundation

let contents = Bundle.main.bundleURL.appendingPathComponent("Contents")
let executables = contents.appendingPathComponent("MacOS")
let runner = executables.appendingPathComponent("NoitaForge.bin").path
let inheritedPath = ProcessInfo.processInfo.environment["PATH"] ?? ""
setenv("PATH", executables.path + ":/usr/bin:/bin:/usr/sbin:/sbin:" + inheritedPath, 1)
setenv("NOITAFORGE_SETUP_CONTENTS", contents.path, 1)
setenv("NOITAFORGE_GUI_PROTOCOL", "1", 1)

var args = ([runner] + CommandLine.arguments.dropFirst()).map { strdup($0) }
args.append(nil)
execv(runner, &args)
perror("NoitaForge")
exit(1)
