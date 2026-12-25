<p align="center">
  <img src="docs/icon.png" width="128" alt="Yuri icon">
</p>

<h1 align="center">Yuri <sub><sup>유리</sup></sub></h1>

<p align="center">
  A Safari-based web browser for macOS.
</p>

<p align="center">
  <a href="https://github.com/JeEonPark/Yuri/releases/latest/download/Yuri.dmg"><strong>Download</strong></a> · <a href="https://yuri.devjonny.me">Website</a>
  · <a href="#build-it-yourself">Build it yourself</a>
  · macOS 26 or later
</p>

---

A native Mac browser with vertical tabs and translucent windows. **Built on WebKit, the same engine as
Safari**, so pages look and run as they do there, without another browser engine to download or
keep in memory. Written in Swift, with no third-party packages.

Yuri is made by one person, who uses it every day. Expect some bugs.

## What's in it

- **Vertical tabs.** Favorites, folders and bookmarks live with your tabs instead of in a separate menu.
- **Profiles.** Work and personal keep their own sign-ins, tabs and color. Swipe the sidebar, or press ⌃1, ⌃2…
- **One search field.** ⌘T searches open tabs, history, bookmarks and the web.
- **Mini windows.** Links from other apps open in a small window for a quick look. ⌘O keeps the page.
- **Floating calls and videos.** Leave the tab and your call or video stays in a small window on top.
- **Chrome extensions.** Open one in the Chrome Web Store and press *Add to Yuri*. Most work; not all.
- **Translation.** Whole pages, using Apple's on-device translation.
- **Claude.** [Claude Code](https://claude.com/claude-code) can work in the tabs you share, while you watch. Off until you turn it on.

## Install

1. Download [Yuri.dmg](https://github.com/JeEonPark/Yuri/releases/latest/download/Yuri.dmg) and open it.
2. Drag Yuri to Applications, and open it from there.

Once a day Yuri asks GitHub if there's a new version. Nothing is downloaded until you say so, and
you can turn it off in Settings → General.

## Privacy

Yuri has no account, no analytics and no server of its own. Besides the pages you visit, it contacts:

- your search engine, for suggestions as you type (Settings → General)
- GitHub, once a day, to ask for the latest version (Settings → General)
- the Chrome Web Store, when you add an extension
- your phone's passkey relay (Google's or Apple's), when you sign in with a passkey on your phone

## Using it with Claude

Turn on **Settings → Claude → Let Claude use Yuri**, then run the command shown there.

- Claude sees the tabs you share with the ✦ and the tabs it opens. It also sees the bookmarks and
  favorites of every profile.
- The tabs it opens use your sign-ins, so it can act as you on those sites.
- It can read everything in a shared tab. While you fill in a password, a card number or a one-time
  code, it's paused in that tab, and goes on by itself once you're signed in. *Resume* lets it go
  on earlier.
- If Claude ran a script in the page before, Yuri reloads the page as you start signing in, so that
  script can't see your password. A password filled in without a click or a key press in the page
  can still come before that.
- It can't see private windows, or tabs showing a file from your Mac.
- Turning the setting off disconnects Claude and unshares every tab.

While this is on, programs running under your account on this Mac can connect to Yuri the same
way Claude does. Leave it off if you don't use it.

## Build it yourself

You need Xcode 26 and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
git clone https://github.com/JeEonPark/Yuri.git
cd Yuri
xcodegen generate
xcodebuild -project Yuri.xcodeproj -scheme Yuri -configuration Release \
  -derivedDataPath build.noindex CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= build
open build.noindex/Build/Products/Release
```

A copy you build yourself doesn't update itself. Some features rely on WebKit interfaces that
aren't public API, so a macOS update can break them.

## License

[MIT](LICENSE). Yuri isn't affiliated with Apple, Google or Anthropic.

---

<p align="center">
  Made in Tokyo by <a href="https://devjonny.me">DevJonny</a>
</p>
