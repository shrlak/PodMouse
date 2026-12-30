# PodMouse

Point and click on a Mac with AirPods, in the case or out of it, with a live 3D model that moves as they do.

![The 3D model: the case open, the case tilted, and the earbuds](Docs/model.jpg)

[Watch the simulation](Docs/simulation.mp4) (45 seconds). It shows made-up motion going through the app's real tracking code.

> **Early version.** It passes its tests in simulation and on recorded motion from a real AirPods Pro 3 case. It hasn't been confirmed with AirPods connected yet.

**[Download PodMouse](https://github.com/shrlak/PodMouse/releases/latest/download/PodMouse.dmg)**. Needs macOS 15 or later and a Mac with Apple silicon.

## Start

1. Open the download, drag PodMouse to Applications and open it. macOS blocks it the first time, because it isn't notarized by Apple: go to System Settings > Privacy & Security and choose **Open Anyway**. To see it work without AirPods, choose **Play a simulation**.
2. Choose **Turn on**. macOS asks for Accessibility, so PodMouse can move the pointer. Out of the case it also asks for Motion, and in the case for Bluetooth.
3. **In the case:** leave both AirPods in, choose **Connect the case**, open the lid, then close it when asked. Four short steps teach PodMouse how the sensor sits in your case. It remembers them.
4. **Out of the case:** put them in your ears and play sound from this Mac. To hold one in your hand instead, choose **Hold an AirPod in your hand**.

| | In the case | Out of the case |
|---|---|---|
| Move | Turn the case | Turn your head or hand |
| Click | Tap the front | Press the stem |
| Right-click | Tap the back | Press twice |
| Scroll on or off | ⌃⌥S | Press three times, or ⌃⌥S |

**For the best accuracy:** during setup, let go of the case while it lies on the table, and hold it straight when asked. Which way is left or right drifts slowly, because the case has no compass. In Laser style that shows after a while: ⌃⌥C puts the pointer back in the middle, and laying the case on a table for a couple of seconds steadies it again.

⌃⌥P turns the pointer on or off, ⌃⌥C centres it, ⌃⌥D holds the button to drag.

**Only tap the front with the lid closed.** With the lid open, double-tapping the front puts the real case into pairing mode.

## What to know about the closed case

Apple has no official way to read motion from a closed case. PodMouse uses a method found by other developers, so an update to macOS or the AirPods may break it. It works with AirPods Pro 2 and Pro 3 only.

- The AirPods disconnect for a moment when a session starts.
- Ending a session uses up diagnostic records stored in the case.
- The case ends each session after about 30 minutes. Open and close the lid to start another.
- If an iPhone is holding the AirPods, turn off its Bluetooth first.

Battery levels appear once the AirPods are connected to this Mac.

## Build and test

`./build.sh`, which needs Xcode, compiles the app, runs every test and leaves `PodMouse.app` here. After a rebuild macOS may stop accepting the old Accessibility permission: remove PodMouse from that list and add it again.

To publish a new version, change the version in `build.sh` and the notes in `Docs/release-notes.md`, then push a matching tag such as `v1.1`, or make a release with that tag on GitHub. GitHub builds the app, tests it and adds the download to the release a few minutes later.

The tests use a pretend case and hand, made as shaky as a real one, plus real recordings of an AirPods Pro 3 case. They don't use Bluetooth or move the pointer. Other commands, run from `PodMouse.app/Contents/MacOS/PodMouse`:

- `--simulate film.mp4` films the simulation
- `--render folder` saves pictures of the 3D model
- `--render-window folder` saves pictures of the app's window

## Where things are

- `Sources/Orientation.swift`: orientation from raw motion, and the setup steps
- `Sources/Pointer.swift`: turning into pointer movement, back taps, clicking
- `Sources/Pipeline.swift`: everything between a sensor reading and the pointer
- `Sources/Sources.swift`: the connections to the case and the earbuds, and battery levels
- `Sources/CaseModel.swift`: the 3D model
- `Sources/Engine.swift`, `Views.swift`: the app
- `Sources/Simulation.swift`, `SelfTest.swift`, `Film.swift`: the simulator, tests and video

Calibrations and logs stay on this Mac, in `~/Library/Application Support/PodMouse`.

## Credits

- Closed-case connection, front-tap detection and the recordings: [AirPointer](https://github.com/musubipapi/airpointer) by Andy Gao, MIT licence (`Vendor/AirPointer/LICENSE`). Changed here to report battery levels and to use PodMouse's name and folder; `Vendor/apply-changes.py` lists the changes.
- The back-tap rule: [MousePods](https://github.com/starman-tech/Mousepods) by Matteo Gaudioso, documentation under CC BY 4.0. Changed here to allow a slower rebound and to ignore taps while the case is moving.
- Battery message format: [LibrePods](https://github.com/kavishdevar/librepods) documentation.
- The 3D model was made from Apple's published sizes and by measuring photos. It contains no Apple files. AirPods is a trademark of Apple Inc.
