<p align="center">
  <a href="https://wemiller.com/apps/haven/"><img src="docs/readme/icon.png" width="128" height="128" alt="Haven's app icon"></a>
</p>

<h1 align="center">Haven</h1>

<p align="center"><b>Your friends and your family. That's the whole product.</b></p>

<p align="center">
  <a href="https://apps.apple.com/app/id6782147901"><img src="docs/readme/app-store.png" height="44" alt="Get Haven on the App Store"></a>&nbsp;
  <a href="https://play.google.com/store/apps/details?id=com.blaineam.haven"><img src="docs/readme/google-play.png" height="44" alt="Get Haven on Google Play"></a>&nbsp;
  <a href="https://apps.microsoft.com/detail/9NKTFH1MF4LM"><img src="docs/readme/microsoft-store.png" height="44" alt="Get Haven from the Microsoft Store"></a>&nbsp;
  <a href="https://wemiller.com/apps/haven/"><img src="docs/readme/website.png" height="44" alt="See more on the website"></a>
</p>

<p align="center">
  <img src="docs/readme/hero.webp" width="100%" alt="Four Haven screens on an iPhone: a circle's feed, a sunset story, a private chat, and a group call">
</p>

Remember when social media was mostly your cousin's dog? Haven brings that back. You make small circles of people you actually know and share photos, stories, messages and calls with them. Newest first, no algorithm, and the feed ends.

What you share is end-to-end encrypted for the circle you picked, and the keys live on your devices, not on a server. There's no sign-up, no email and no phone number. You invite people with a link or a QR code.

## What's inside

- **Circles.** One for the family, one for the band, one for the book club. Before you post, Haven names the circle and counts who will see it.
- **Stories with a bit of film in them.** Shoot in the app, pick a warm filter, and add a song that plays through each viewer's own music subscription.
- **Messages and calls.** One friend or the whole group, with screen sharing for the "no, the other button" moments.
- **Nearby.** At a campsite with no signal, phones close to each other can pass posts along over Bluetooth and Wi-Fi.
- **A mailbox of your own.** Leave Haven running on an old computer and it becomes your circle's relay. It keeps sealed posts for friends who are offline, and it can't read them.

## Get it

Haven is free, with no ads and no tracking.

- [iPhone, iPad and Mac](https://apps.apple.com/app/id6782147901), with iOS 17 or macOS 14 or later
- [Android](https://play.google.com/store/apps/details?id=com.blaineam.haven), 10 or later
- [Windows](https://apps.microsoft.com/detail/9NKTFH1MF4LM)
- [Linux and Steam Deck, and the stand-alone relay](https://github.com/blaineam/Haven/releases/latest)
- [Any web browser](https://wemiller.com/apps/haven/app/), once you approve it from Haven on your phone

## About that privacy

The encryption mixes classical and post-quantum cryptography. No Haven-run server holds your content. We do run a small function that delivers notifications, and it stores anonymous identifiers, never content.

The security audits so far are internal ones. Nobody has been paid to do an outside audit, so if you like taking things apart, please do. Start with [the security model](docs/SECURITY.md) and [the threat model](docs/THREAT-MODEL.md).

## Build it yourself

Every app shares one Rust core, and you can test that part on its own:

```sh
git clone https://github.com/blaineam/Haven.git
cd Haven/core
cargo test
```

For the iPhone and Mac app you also need Xcode, [XcodeGen](https://github.com/yonaskolb/XcodeGen) and `rustup`:

```sh
cd ../apple
./build-rust-xcframework.sh
xcodegen generate
open Haven.xcodeproj
```

There are guides for [Windows and Linux](desktop/README.md), for [running a relay](relay/README.md), and for [how it all works](docs/HOW-IT-WORKS.md).

## Join the circle

Bugs, ideas and pull requests are all welcome. [Open an issue](https://github.com/blaineam/Haven/issues), or read [how to contribute](CONTRIBUTING.md) first. We keep things friendly here, and the [code of conduct](CODE_OF_CONDUCT.md) says how. For a security problem, please use **Report a vulnerability** on the Security tab.

## License

Haven's code is free software under the [GNU AGPL, version 3 or later](LICENSE), with an [extra permission for app stores](LICENSE-EXCEPTIONS.md). Read it, learn from it, change it and share it, as long as you pass the same freedoms on, even if you only run it as a service.

The name, icon and artwork stay with Haven, and [TRADEMARKS.md](TRADEMARKS.md) explains what that means for a fork. Parts made by other people keep [their own licenses](THIRD_PARTY_NOTICES.md).

<p align="center"><sub>Made by <a href="https://wemiller.com">Blaine Miller</a>, along with <a href="https://wemiller.com/apps/">a whole family of apps</a>.</sub></p>
