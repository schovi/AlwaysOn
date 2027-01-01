<img src="assets/icon.svg" width="96" alt="">

# Always On

A menu bar app for macOS that keeps your Mac awake, even with the lid closed. Right-click the cup to turn it on, right-click it again to turn it off.

No timers, no triggers, no settings window. One Swift file, no dependencies.

![The Always On download page](assets/page.png)

## Install

1. Download **[AlwaysOn.dmg](https://github.com/bespaloff/AlwaysOn/releases/latest/download/AlwaysOn.dmg)**. The same file is on the download page at [alwayson.bots.partners](https://alwayson.bots.partners).
2. Open it and drag Always On into your Applications folder.
3. Open Always On from Applications. A cup appears in the menu bar.

The download is signed and notarized by Apple, so the first time macOS only asks the usual question about opening an app downloaded from the internet. It needs macOS 13 or later and runs on Apple silicon and Intel.

## Use

- **Right-click the cup** (or Control-click) to toggle. A filled cup means Always On is active. An outline cup means normal sleep: Always On is off, or paused on low battery.
- **Click the cup** for the menu. The grey lines under **Keep Mac Awake** show what Always On is doing right now.
- **Stay Awake With Lid Closed** starts on. Turn it off and closing the lid sleeps the Mac, even on power.
  - **Also on Battery** starts on. Turn it off to let macOS handle lid-close sleep on battery. The app still blocks idle sleep while the lid is open.
  - **Reliable Mode** starts off and asks for your password once. It stops the Mac from falling asleep when a display is plugged in or unplugged while the lid is closed. Turning it off asks again and removes its rule.
- **Keep Desktop Unlocked, Only Dim Display** starts off. It is for automation, AI agents and other apps that need to use the screen while you are away. When macOS would turn the display off, the built-in panel dims to zero instead, so it looks off, and the keyboard light turns off with it. Set that time in System Settings > Lock Screen; with Never, the panel does not dim. It also does not dim while another app keeps the display on, such as a video player or a call; the menu names that app. Input restores the previous brightness of both. Other displays stay on.
- **Pause Below 10% Battery** starts on. On battery below 10%, all of the above pauses and the Mac sleeps as usual. It continues when you connect power.
- **Always On Help** explains every option in the app.
- Your choice is remembered across restarts. Quitting the app restores normal sleep.

Only dimming the display uses more power than turning it off. While it is on, macOS does not start the screen saver or turn the display off by itself, so the Mac does not lock on its own and the desktop can remain unlocked while the panel looks off. Manual lock (Control-Command-Q) still works. If the app exits unexpectedly while dimmed, use the brightness keys to restore brightness, and the keyboard brightness control in Control Center for the keyboard light.

## How it works

Everything is in [`main.swift`](main.swift). There are three layers.

1. **Power assertions.** The app holds `PreventUserIdleSystemSleep` and `PreventSystemSleep`, the same mechanism the `caffeinate` command uses. This stops idle sleep, and macOS releases the holds by itself if the app dies. It does not stop lid-close sleep.
2. **Lid-close override.** The app calls `kPMSetClamshellSleepState` on the kernel's power manager (`IOPMrootDomain`), which tells it not to sleep when the lid closes. This needs no admin rights. The system power daemon can clear the flag when a display is connected or disconnected. In basic mode the app restores it every 2 seconds. If the lid is closed when the flag clears, macOS can sleep before the app restores it.
3. **Reliable Mode (optional).** To close that gap the app can flip macOS's global sleep switch with `pmset -a disablesleep 1`, which the kernel honours for every kind of sleep. Once the kernel confirms the block, the app checks it on power changes and about every 30 seconds. Setup asks for your password once and installs `/etc/sudoers.d/alwayson`. The rule permits exactly two commands without a password, `pmset -a disablesleep 0` and `pmset -a disablesleep 1`, and is checked with `visudo` before it is put in place. A small shell process waits next to the app and lifts the block if the app is force-quit or crashes. You are offered Reliable Mode the first time you switch the cup on, and it is in the menu afterwards.

## Good to know

- **Battery.** An awake Mac uses power. Always On pauses below 10% battery and continues once you connect power. With Pause Below 10% Battery off, it keeps going, but Reliable Mode still lifts its block at 5% so macOS can put itself to sleep safely.
- **Heat.** A Mac that is awake inside a closed bag gets warm. Switch the cup off, or turn off Also on Battery, before you pack it.
- **Apple menu → Sleep** does nothing while Reliable Mode is active. With Also on Battery off, Reliable Mode pauses until you reconnect external power.
- **Force-quitting** the app while it is on can leave the lid-close override in place. Open the app again and switch the cup off to put things right. If the menu says that sleep is still blocked, choose Turn Sleep Back On, or run `sudo pmset -a disablesleep 0`.
- **Privacy.** The app never connects to the internet.

## Remove

Turn off Reliable Mode if you set it up, which also removes its rule. Then quit from the menu and drag the app to the Trash.

If the app is already gone, remove the rule yourself:

```sh
sudo rm /etc/sudoers.d/alwayson
```

## Build from source

You need the Xcode command line tools (`xcode-select --install`). Nothing else.

```sh
./build.sh            # builds build/AlwaysOn.app for Apple silicon and Intel, signed for this Mac only
./build.sh install    # also copies it to /Applications and launches it
./build.sh release    # Developer ID signing, notarization, and build/AlwaysOn.dmg
```

`release` needs a Developer ID Application certificate and a `notarytool` keychain profile. Set `ALWAYSON_SIGN_IDENTITY` and `ALWAYSON_NOTARY_PROFILE` if yours are named differently from the defaults in the script.

The download page lives in [`site/`](site). `./deploy.sh` fills in the version, size and checksum and uploads it over SSH to the server named in `DEPLOY_HOST`.

## Automatic releases

Merging a pull request into `main` publishes a new version by itself.

1. GitHub Actions builds the app on a hosted Mac, signs it with the Developer ID certificate, has Apple notarize it, and attaches `AlwaysOn.dmg` to a new GitHub release. See the [workflow](.github/workflows/release.yml). Pull requests only get a build check and never see the signing secrets.
2. The web server checks GitHub every five minutes and copies the new release onto the download page. That is [`server/update.sh`](server/update.sh), run from cron. Nothing on GitHub needs access to the server.

A release is named after the version in `Info.plist`. If that version was already released, a patch number is added: 1.1, then 1.1.1, then 1.1.2. Changes that only touch the README do not trigger a release.

Signing needs five repository secrets. Set them once by running `./scripts/setup-ci-secrets.sh` on a Mac that has the certificate. Until they exist, merges are built but not released.

## Status

Built and tested on macOS 27 on Apple silicon. The Intel build has only been run under Rosetta. Reliable Mode is the newest part and has had little real-world testing so far, so reports are welcome.

## License

[MIT](LICENSE). Do what you like with it.

The fonts in `site/fonts` are Source Serif 4 and Instrument Sans, both under the SIL Open Font License; their license files are next to them.
