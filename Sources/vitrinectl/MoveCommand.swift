import Foundation
import VitrineCore

/// `vitrinectl move <name> --to FOLDER|library`
func moveVM(_ args: Args) throws {
    try args.requireKnown(options: ["to"], flags: [])
    let bundle = try VMLibrary.find(args.arg(0, "name"))
    guard let to = args.options["to"], !to.isEmpty else { die("missing --to FOLDER, or --to library to bring the VM back") }
    let folder = to == "library" ? nil : URL(fileURLWithPath: (to as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
    let plan = try VMMove.plan(bundle, to: folder)
    if let size = plan.size {
        fputs("copying \(formatBytes(size)) to the disk “\(plan.volume)”; Ctrl-C leaves the VM where it is\n", stderr)
    }
    if folder != nil, plan.isUnencrypted {
        fputs("note: the disk “\(plan.volume)” isn't encrypted; whoever has it can read the VM and its account's password\n", stderr)
    }
    if folder != nil, plan.ignoresOwnership {
        fputs("note: the disk “\(plan.volume)” ignores ownership; every user of a Mac that it is connected to can read the VM\n", stderr)
    }
    nonisolated(unsafe) var shown = -1
    let outcome = stoppable(leaves: "\(bundle.name) is where it was") { cancellation in
        try VMMove.move(bundle, to: folder, cancellation: cancellation) { step in
            // Reading the copy back takes about as long as writing it.
            let done = (step.stage == .copying ? 0 : 0.5) + step.fraction / 2, percent = Int(done * 100)
            if plan.size != nil, isatty(STDERR_FILENO) != 0, percent != shown {
                shown = percent
                progressBar(done, step.stage == .copying ? "copying " : "checking")
            }
        }
    }
    if shown >= 0 { fputs("\n", stderr) }
    print("moved \(bundle.name) → \(outcome.bundle.url.path)")
    if let problem = outcome.problem { fputs("warning: \(problem.localizedDescription)\n", stderr) }
    if outcome.trashed != nil {
        print("the original is in the Trash" + (plan.size == nil ? "" : " and takes up its space until you empty it"))
    }
}
