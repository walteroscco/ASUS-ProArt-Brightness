# ProArt Brightness

A desktop widget for macOS that controls the brightness of external monitors. It changes the monitor's real backlight using DDC/CI, the same setting as the monitor's own menu.

![The widget on the desktop](screenshot.png)

Made for and used with two ASUS ProArt PA278QV monitors. Other external monitors that support DDC/CI may work too.

## Features

- One slider per monitor, or move them all together
- Looks like the macOS desktop widgets: see-through while you use other windows, solid when you click the desktop
- Lines up with your other widgets and moves out of their way
- Menu bar icon to show or hide it, and an option to open at login
- **Identify** shows each monitor's number on its screen

## Requirements

- Apple Silicon Mac (M1 or later)
- macOS 13 or later
- DDC/CI turned on in the monitor's menu

For Intel Macs, try [MonitorControl](https://github.com/MonitorControl/MonitorControl).

## Install

1. Click **Code > Download ZIP** on this page and unzip it.
2. In Terminal, type `bash` and a space, drag in `install.sh`, and press Return.

If macOS asks to install Apple's Command Line Tools, let it finish, then run the same line again. The app is built on your Mac and placed in the Applications folder inside your home folder.

To uninstall, turn off **Open at login**, quit the app, and move it to the Trash.

## Command line

```sh
app="$HOME/Applications/ProArt Brightness.app/Contents/MacOS/ProArtBrightness"
"$app" --list
"$app" --set 1 60
"$app" --set all 75
```

## Troubleshooting

- **A slider is greyed out:** turn on DDC/CI in the monitor's menu, then right-click the widget and choose **Refresh**. A direct USB-C or USB-C to DisplayPort cable is the most reliable.
- **A slider springs back:** the picture mode, HDR or auto-dimming may be locking brightness.
- **The see-through look is wrong:** right-click the widget and turn on **Simpler see-through look**.

## Good to know

macOS has no public way to send DDC commands on Apple Silicon or to copy its widget look, so this app uses private Apple interfaces. A macOS update could break it. Apple's own widgets can't be moved by other apps, so this one moves instead.

## Credits

Display matching is based on [m1ddc](https://github.com/waydabber/m1ddc) by waydabber (MIT). Built with Claude.

Not affiliated with ASUS or Apple. MIT License.
