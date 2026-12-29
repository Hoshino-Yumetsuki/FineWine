import Foundation
import FineWineCore

// Besides the menu bar app, FineWine can be started by its Steam tool’s script as
// `FineWine --steam-run <verb> <program> …`, which starts one game for the Mac Steam client
// and ends when the game does. Command-line entry points create no menu bar item.
let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.first == "--kmdf-run" {
    exit(KMDFRunCommand.run(Array(arguments.dropFirst())))
}
if arguments.first == "--steam-run" {
    exit(SteamRunCommand.run(Array(arguments.dropFirst())))
}
// `FineWine --prepare-shaders <lists folder> <Metal cache folder>`: shader preparation, started
// by the app while the Mac is idle (ShaderPreparationScheduler). One process per cache folder,
// as Metal's cache folder is set once for a process.
if arguments.first == "--prepare-shaders" {
    exit(PrepareShadersCommand.run(Array(arguments.dropFirst())))
}
FineWineApp.main()
