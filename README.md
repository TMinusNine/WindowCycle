# WindowCycle

A small macOS menu bar app that steps through every open window, on every desktop, with <kbd>⌃</kbd><kbd>⌥</kbd><kbd>←</kbd> and <kbd>⌃</kbd><kbd>⌥</kbd><kbd>→</kbd>.

![A row of app icons with one selected, and the window's title underneath](docs/icons.png)

Hold <kbd>⌃</kbd><kbd>⌥</kbd> and press an arrow to move through the windows. Let go to switch to the selected one, or press <kbd>esc</kbd> to stay where you are. A quick tap switches straight away, without showing the strip.

Windows keep a fixed order, desktop by desktop and left to right on each, so pressing an arrow repeatedly visits all of them instead of bouncing between the last two. Minimized windows and hidden apps are left out.

## Options

In the menu:

- **Current Desktop Only** skips windows on other desktops.
- **Show Window Previews** shows a picture of each window instead of its app's icon. Needs macOS 26.
- **Open at Login**

![The same strip with a small picture of each window](docs/previews.png)

*Both pictures show made-up windows.*

## Requirements

- macOS 13 or later. Built and tested on an Intel Mac running macOS 26; not tested on Apple silicon or on earlier versions.
- To build it: Xcode or its Command Line Tools, with the macOS 26 SDK.

## Build and install

```sh
git clone https://github.com/TMinusNine/WindowCycle.git
cd WindowCycle
./build.sh --install
```

This copies the app to `/Applications` and opens it. Without `--install`, it only builds `WindowCycle.app` in the same folder.

If you have an Apple Development certificate, the build is signed with it. Without one, macOS sees each new build as a different app, and you have to allow it again.

## Permissions

- **Accessibility**, to bring windows forward and read their titles.
- **Screen Recording**, only if you turn on window previews. The pictures are taken when the strip appears, are never saved, and are dropped when you let go.

WindowCycle makes no network connections.

## Good to know

- macOS has no public way to list or focus windows on other desktops, so WindowCycle uses SkyLight, a private Apple framework. A macOS update could break it. If a part it needs is missing, it says so and quits.
- If another app already uses <kbd>⌃</kbd><kbd>⌥</kbd> with the arrow keys, WindowCycle says so and quits. Change the shortcut in the other app first.
- The test that tells real windows from helper windows is the one used by [yabai](https://github.com/koekeishiya/yabai).

## Uninstall

Turn off **Open at Login**, choose **Quit WindowCycle**, and delete `/Applications/WindowCycle.app`.

## License

[MIT](LICENSE)
