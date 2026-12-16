# HandyTerminal

I’d have a terminal open for a local server, another one running a build and a few more scattered across my desktop. I wanted all of them out of my way. I also wanted every single one of them to keep running.

So I tucked them into a tray at the top of my Mac’s screen.

![HandyTerminal pulled down over the desktop with shell tabs and the results of a test run](https://raw.githubusercontent.com/Tsohnle95/Tsohnle95.github.io/4922ea363ea03eb77daa3893b7085c0b9ab3a6b3/img/handy-desktop.png)

Hold the **backtick key** (`` ` ``) and **scroll down** on the screen you’re using. You can start typing as soon as the tray slides down. Scroll back up with the key held and the tray disappears. Pull it down again and you can see how that build went.

I use backticks all the time when I’m writing code, so tapping the key still types one.

## Install it on your Mac

You’ll need macOS 14 or later, the Xcode Command Line Tools and Rust. From the root of this repo, run

```sh
sh app/scripts/bundle.sh --install
open -a HandyTerminal
```

Allow **Accessibility** and **Input Monitoring** when prompted so the gesture works while you’re in another app. The terminal icon in the menu bar also lets you show the tray, restart a shell or quit.

## The shortcuts I use

| Shortcut | What it does |
| --- | --- |
| ⌘T | Open another shell |
| ⌘1 through ⌘9 | Jump straight to a tab |
| ⌘F | Search previous output. Return and Shift+Return move between matches |
| ⌘C and ⌘V | Copy selected text and paste |
| ⌘W | Close the current shell and end its session |
| ⌘R | Restart the current shell |

## Make it yours

HandyTerminal reads `~/.config/handy-terminal/config` when it starts. Here’s an example.

```ini
font = Menlo        # any installed font family or PostScript name
font_size = 12
padding = 14        # horizontal grid inset, points
height = 0.42       # panel height as a fraction of the screen
opacity = 0.55      # background fill over the vibrancy
scrollback = 2000   # history lines
```

Every key has an environment override for quick experiments including `HT_FONT`,
`HT_FONT_SIZE`, `HT_PADDING`, `HT_HEIGHT`, `HT_OPACITY`, `HT_SCROLLBACK`.
Restart the app after changing anything.

I originally got this working with [Hammerspoon and kitty](legacy/README.md). The current version is one Rust app. I wrote about [how the gesture works](https://tsohnle95.github.io/handy-terminal.html), and there’s more in the [build guide](BUILD.md) and [technical notes](docs/app.md).

[MIT licence](LICENSE)
