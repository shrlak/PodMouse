Point and click on a Mac with AirPods, in the case or out of it, with a live 3D model that moves as they do.

**Needs** macOS 15 or later and a Mac with Apple silicon. The closed case works with AirPods Pro 2 and Pro 3 only.

## Install

1. Download `PodMouse.dmg`, open it and drag PodMouse to Applications.
2. Open PodMouse. macOS blocks it the first time, because it isn't notarized by Apple.
3. Go to System Settings > Privacy & Security, scroll down and choose **Open Anyway**.

To see it work without AirPods, choose **Play a simulation**.

## Good to know

- This is an early version. It passes its tests in simulation and on recorded motion from a real AirPods Pro 3 case, but hasn't been confirmed with AirPods connected yet.
- Reading motion from a closed case uses an unofficial method, so an update to macOS or the AirPods may break it. Ending a session uses up diagnostic records stored in the case.
- The [README](https://github.com/shrlak/PodMouse#readme) has the setup steps and controls.

The closed-case connection is built on [AirPointer](https://github.com/musubipapi/airpointer) by Andy Gao (MIT). An independent app, not made or endorsed by Apple.
