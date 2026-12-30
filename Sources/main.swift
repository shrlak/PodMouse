import Foundation

// With no arguments this is the app. The rest is for building and checking it, without opening a window.
//   --self-test [recordings.csv]   run every check
//   --simulate film.mp4            film the simulation
//   --stills folder seconds        save a frame of it every so often
//   --render folder                pictures of the 3D model
//   --render-window folder        pictures of the app's window
//   --icon folder                  the app icon, as an .iconset
setvbuf(stdout, nil, _IOLBF, 0)
let arguments = Array(CommandLine.arguments.dropFirst())
func file(_ i: Int) -> URL {
    guard arguments.count > i else { fputs("\(arguments[0]) needs a path.\n", stderr); exit(2) }
    return URL(fileURLWithPath: arguments[i])
}
do {
    switch arguments.first {
    case "--self-test": exit(SelfTest.run(fixtures: arguments.count > 1 ? arguments[1] : nil))
    case "--simulate": try Film().make(to: file(1)); exit(0)
    case "--stills": try Film().make(to: file(1), stills: arguments.count > 2 ? Double(arguments[2]) ?? 2 : 2); exit(0)
    case "--render": try Pictures.model(to: file(1)); exit(0)
    case "--render-window": try MainActor.assumeIsolated { try Pictures.window(to: file(1)) }; exit(0)
    case "--icon": try Pictures.icon(to: file(1)); exit(0)
    case let option? where option.hasPrefix("--"): fputs("PodMouse doesn’t know \(option).\n", stderr); exit(2)
    default: PodMouseApp.main()
    }
} catch {
    fputs("\(error.localizedDescription)\n", stderr); exit(1)
}
