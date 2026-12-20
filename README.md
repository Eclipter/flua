<p align="center">
  <picture><source media="(prefers-color-scheme: dark)" srcset="Resources/WordmarkDark.svg"><img src="Resources/Wordmark.svg" alt="Flua" height="112" align="middle"></picture><img src="Resources/AppIconRounded.png" alt="" width="112" height="112" align="middle">
</p>

<p align="center">
  Completely free live wallpapers for your Mac Desktop, Lock Screen and Screen Saver.
</p>

<p align="center">
  <img src="Resources/BadgeMacOS.svg" alt="macOS 27+" height="26" align="middle">
  <a href="LICENSE"><img src="Resources/BadgeLicense.svg" alt="MIT license" height="26" align="middle"></a>
</p>

## • Features •

| Feature | Support |
| --- | :---: |
| Live wallpapers, including 11 built-in scenes | ✅ |
| Per-display wallpapers | ✅ |
| Lock Screen wallpapers | ✅ |
| Screen Saver wallpapers | ✅ |
| Native macOS playback (continues after Flua quits) | ✅ |
| Speed and dimming controls | ✅ |
| Create your own wallpapers from images and videos | ✅ |
| Interactive wallpapers | ❌ |
| Audio-reactive wallpapers | ❌ |
| Wallpaper audio | ❌ |
| Wallpaper playlists | ✅ |
| Low Power Mode, low-battery and unplugged pauses with in-app setup and status | ✅ |
| Curate your own local wallpaper library | ✅ |
| Online wallpaper downloads | Search and browse 6 live publisher collections |

## • >1 physical displays •

Not tested. It would be nice to receive your feedback and bug reports.

## • Installation •

Run in Terminal to install the latest release:

```sh
curl -fsSL https://raw.githubusercontent.com/Eclipter/flua/main/install.sh | bash
```

If the installer reports that the copy of Flua at the destination is running, quit that copy and run the command again.

Flua includes Sparkle in every app build and checks for updates automatically. Choose **Check for Updates…** after Settings in the menu bar dropdown or in **Settings → About** to check now. Manual checks show a prompt before installing an update. Open **Settings → Updates** to turn off checks or opt into automatic installation when Flua quits. If your version has no Updates section, run the installer once to switch to an updater-enabled release.

## • Building from source •

<details>
<summary>Show build instructions</summary>

Requires Apple’s Swift command-line tools and the macOS 27 SDK. The build downloads and embeds the pinned Sparkle updater, verifying its archive against a pinned SHA-256 digest.

```sh
git clone https://github.com/Eclipter/flua.git
cd flua
make build
make test
mv build/Flua.app /Applications
open /Applications/Flua.app
```

</details>
