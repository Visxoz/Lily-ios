<div align="center">

<img src="docs/banner.svg" width="100%" alt="Lily: a native YouTube Music client for iPhone and iPad">

<br>

[![Release](https://img.shields.io/github/v/release/Visxoz/Lily-ios?style=flat&labelColor=18181b&color=d65db1&label=release)](https://github.com/Visxoz/Lily-ios/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/Visxoz/Lily-ios/total?style=flat&labelColor=18181b&color=d65db1&label=downloads)](https://github.com/Visxoz/Lily-ios/releases)
[![iOS 26](https://img.shields.io/badge/iOS-26-0a84ff?style=flat&labelColor=18181b&logo=apple&logoColor=white)](#install)
[![iPadOS 26](https://img.shields.io/badge/iPadOS-26-0a84ff?style=flat&labelColor=18181b&logo=apple&logoColor=white)](#at-home-on-ipad)
[![Licence](https://img.shields.io/github/license/Visxoz/Lily-ios?style=flat&labelColor=18181b&color=3f3f46&label=licence)](LICENSE)

<br>

<a href="https://visxoz.github.io/Lily-ios/add/altstore.html"><img src="docs/add-altstore.svg" width="300" alt="Add to AltStore"></a>&nbsp;&nbsp;<a href="https://visxoz.github.io/Lily-ios/add/sidestore.html"><img src="docs/add-sidestore.svg" width="300" alt="Add to SideStore"></a>
<br>
<a href="https://visxoz.github.io/Lily-ios/add/zeus.html"><img src="docs/add-zeus.svg" width="300" alt="Add to Zeus"></a>&nbsp;&nbsp;<a href="https://visxoz.github.io/Lily-ios/add/feather.html"><img src="docs/add-feather.svg" width="300" alt="Add to Feather"></a>
<br>
<a href="https://github.com/Visxoz/Lily-ios/releases/latest"><img src="docs/get-github.svg" width="300" alt="Download the IPA from GitHub"></a>

New to sideloading? **[Here's how to get set up](#new-to-sideloading)**.

<a href="https://github.com/Visxoz/lily"><img src="docs/windows.svg" width="300" alt="Lily for Windows"></a>

<br>

<img src="docs/hero.svg" width="100%" alt="Currents downloaded to play offline under the glass tab bar, Now Playing on the Spotify Canvas of Drake's National Treasures, and NewJeans' Attention lit word by word, translated, with the lyrics options open">

<img src="docs/hero-captions.svg" width="100%" alt="Liquid Glass in the tab bar, mini player and icon; moving covers, from Apple Music covers and Spotify Canvas; and Automix and crossfade">

<br>

**[Why Lily](#why-lily)** · **[Looks](#make-it-yours)** · **[iPad](#at-home-on-ipad)** · **[iPhone Duo](#made-for-iphone-duo)** · **[Install](#install)** · **[Your account](#your-account)** · **[Under the hood](#under-the-hood)**

</div>

## Why Lily

<table>
<tr>
<td width="33%" valign="top">

### Moving covers
Where an album has a moving cover, Now Playing plays it full screen as in Apple Music, and so does the lock screen. Sign in to Spotify in **Settings ▸ Appearance** and songs show their Canvas.

</td>
<td width="33%" valign="top">

### Lyrics, word by word
Tap the lyrics button in Now Playing for lyrics that light up word by word as they're sung, duets and backing vocals included. Tap a line to jump to it, translate or romanise them on the phone, or share a few lines as a picture.

</td>
<td width="33%" valign="top">

### Automix
Blends each song into the next like a DJ, over a fade-out or a quiet intro, on the bar or the beat, nudging the tempo to meet when it's close. It trades the bass, sweeps or echoes out, and uses singing detection and timed lyrics to keep two singers from overlapping. Turn it on in **Settings ▸ Playback**. The optional **Automix models** download adds beat and vocal detection on the CPU while the screen is locked. If you have beat detection already, tap **Update** to add the vocal models. With Automix off, songs follow on gaplessly.

</td>
</tr>
<tr>
<td width="33%" valign="top">

### Sound
256 kbps Opus with Premium, volume levelling, a ten-band equaliser with AutoEq's correction for your headphones, wide stereo, and reverb that plays the music in a room, a hall or a cathedral, on Apple's own audio engine.

</td>
<td width="33%" valign="top">

### Takes it offline
Download songs, albums and playlists to play anywhere. Smart downloads, in **Settings ▸ Downloads**, keeps the songs you play and more like them on the phone, picked afresh each day. Albums, playlists and artists you've opened, and songs you've played lately, work offline too.

</td>
<td width="33%" valign="top">

### Native
Swift and SwiftUI from top to bottom, with no web wrapper, in eleven languages. Siri and Shortcuts can play, pause, skip and search, and a Home Screen widget shows the song playing with its controls. It reopens on the song you left, at the second you left it.

</td>
</tr>
</table>

<img src="docs/gallery.svg" width="100%" alt="Tame Impala's artist page, a search for LONOWN, and the Currents album page frosted over its cover">

## Make it yours

<img src="docs/looks.svg" width="100%" alt="Three looks, Black, Dark and Light, and nine accents: Lily's orchid, Red, Orange, Green, Teal, Blue, Purple, Pink, or one from the artwork">

## At home on iPad

<img src="docs/ipad-shots.svg" width="100%" alt="iPad in landscape, with Now Playing beside its lyrics, and the Currents album beside its tracks with the tab rail down the left edge and the mini player along the bottom">

Lily runs on iPad in any orientation. The tabs sit in a rail down the left edge and the mini player runs along the bottom, both under your thumbs, and in landscape the player sits beside its lyrics or queue and albums beside their tracks. The side-by-side layouts need iPadOS 27.1 or later.

## Made for iPhone Duo

<img src="docs/duo-shots.svg" width="100%" alt="iPhone Duo open, with Now Playing beside its lyrics and the Currents album beside its tracks, and stood half open, with the artwork on the upright half and the controls on the flat half">

Open it up and every screen is laid out again for its two halves: the player beside its lyrics or queue, and albums beside their tracks. Stand it half open and the artwork faces you, with the controls on the flat half. The open layouts need iOS 27.1 or later.

## Install

<a name="new-to-sideloading"></a>
<details>
<summary>New to sideloading?</summary>

You'll need one of these stores on your iPhone or iPad first:

- **SideStore** ([setup guide](https://docs.sidestore.io/docs/installation/prerequisites)) or **AltStore** ([Windows](https://faq.altstore.io/altstore-classic/how-to-install-altstore-windows) · [Mac](https://faq.altstore.io/altstore-classic/how-to-install-altstore-macos)): you need a free Apple ID, and a computer only for setup. After that they refresh apps from your phone over Wi-Fi with a VPN app on; for AltStore, set up [Remote AltServer](https://faq.altstore.io/altstore-classic/remote-altservers) first. Use AltStore Classic: AltStore PAL only installs apps notarised by Apple.
- **Zeus** ([getzeus.app](https://getzeus.app/)): also works with a free Apple ID (or your own certificate), and refreshes apps on your phone over Wi-Fi with LocalDevVPN.
- **Feather** ([GitHub](https://github.com/claration/Feather)): best if you already have a paid developer certificate.

</details>

1. On your iPhone or iPad, tap **Add to AltStore**, **Add to SideStore**, **Add to Zeus** or **Add to Feather** at the top of this page.
2. Your store opens and adds Lily's source. Install Lily from it.
3. That's it: Lily works signed out straight away, and new versions show up in your store as updates.

If a button does nothing, add the source by hand: copy this link, and paste it in your store's **Sources** tab.

```
https://github.com/Visxoz/Lily-ios/releases/latest/download/source.json
```

Or grab `Lily.ipa` from the [latest release](https://github.com/Visxoz/Lily-ios/releases/latest) and open it with any of them.

> [!NOTE]
> Apps signed with a free Apple ID last seven days. AltStore, SideStore and Zeus refresh them in the background; if they haven't, open the store and tap **Refresh All**.

> [!WARNING]
> Lily is an unofficial client. It uses YouTube's undocumented API, which is against YouTube's terms of service. Google could ask you to confirm you're not a bot or sign the session out, and could in principle restrict the account. A separate account is the safest choice.

## Your account

Tap the account button, then **Settings ▸ Account ▸ Sign in**, and sign in on Google's own page. Home, Library and history become yours, and you can save albums and playlists, subscribe to artists, and edit your own playlists. Library gathers your podcasts and the songs and albums you've uploaded. Signed in or not, Release Radar finds new releases from artists you play, and Replay shows what you played most each month. What you play counts towards your YouTube history unless you turn off **YouTube history** in **Settings ▸ Account**. The sign-in is kept in the iPhone's Keychain, for this device only.

To scrobble, tap **Settings ▸ Account ▸ Last.fm ▸ Connect**, or paste your ListenBrainz user token under **ListenBrainz**.

## Under the hood

Everything you see and hear is native code, written in Swift. A web view appears only to show Google's or Spotify's sign-in page, out of sight for the lyrics hub's Cloudflare check, and for Monochrome's check with **Lossless** on, which shows Cloudflare's box on a small card only when Cloudflare wants a tap.

<details>
<summary><b>How it works</b></summary>
<br>

```mermaid
flowchart LR
    yt(["YouTube Music"]) -->|InnerTube| pages["Pages, search,<br/>radio, lyrics"]
    yt -->|player endpoint| url["Stream URL<br/>visionOS, then the web client with a PO token,<br/>then YouTube's iPhone producer app"]
    premium["Premium<br/>web player's code, cut down natively,<br/>run in a throwaway JavaScriptCore"] -.-> url
    url --> dl["Download<br/>1 MB ranges, to a disk cache"]
    dl --> dec["Demux and decode<br/>WebM and MP4, Opus and AAC"]
    dec --> fx["Levelling, EQ, reverb,<br/>gapless, Automix"]
    fx --> out(["AVAudioEngine"])
    pages --> ui["SwiftUI"]
```

Most YouTube clients get stream URLs that YouTube's player JavaScript has to unscramble. The visionOS client gets plain ones, so the app asks as that client and needs no JavaScript engine, falling back to the web client with a PO token if YouTube changes it, at the same quality, and to YouTube's iPhone producer app's AAC only if that fails too. With Premium, the app unscrambles the web player's URLs itself, in a short-lived JavaScriptCore context with a cut-down copy of the player.

Apple's AudioToolbox decodes Opus, but can't read the WebM files YouTube keeps it in, so the app reads them itself and hands AudioToolbox the packets as they download.

The app talks only to YouTube's hosts, plus GitHub for updates, AutoEq's corrections and the Automix models when you download them (and, with **Block AI music** on, for the list of AI artists), Apple Music's and Spotify's for moving covers, Better Lyrics' hub, lrc.red, LRCLIB, KuGou (Tencent Music, in China) and NetEase Cloud Music (in China) for lyrics (sent a song's title, artist and length while lyrics are open, and the hub its video ID too; KuGou only when the others have no word timing, NetEase only when they have no timed lines), SponsorBlock for parts of music videos and episodes to skip (sent only the start of a hash of the video's ID), Monochrome only with **Lossless** on (sent the title and first artist of each song you play or that's up next; it and Cloudflare, whose check it runs behind, see your IP address, the check even past Lily's own proxy, and browser details, and both can recognise the device while Lossless is on; the audio comes from servers Monochrome chooses, currently Cloudflare's storage, which see your IP address and which Lily doesn't choose or vet; turning Lossless off deletes Monochrome's session and the check's data from the device), and Last.fm and ListenBrainz if you connect them, each checked against an allowlist, apart from those audio servers, which need only be a public address that isn't one of Lily's own.

The hub wants a pass from Cloudflare's check, which the app runs about once a day in a hidden web view. It follows the proxy set in iOS, or an HTTP or SOCKS5 proxy of your own entered in **Settings ▸ Account ▸ Proxy**, used from Lily's next start.

With **Lossless** on, Monochrome's session comes from the same kind of check. If Cloudflare wants you to tap its box, Lily shows it on a small card over whatever you're doing; it comes at most once every half hour, and **Not now** closes it, after which Lily won't ask again until you turn **Lossless** off and on or reopen the app. The check's cookies stay on your phone, in a store of their own, so Monochrome and Cloudflare can recognise you next time and skip the tap; turning **Lossless** off deletes them. Monochrome doesn't have every song and can be slow or down, which Lily can't fix, so those songs play from YouTube; songs usually take up to two seconds longer to start while Lily asks, more if its server is slow, and each lossless song downloads whole as it starts.

</details>

<details>
<summary><b>Building from source</b></summary>
<br>

You need Xcode 27.2. There are no dependencies to fetch.

```sh
cd Packages/YTMKit
swift test               # the unit tests
swift run ytmcheck all   # checks every page, stream and decode path against live YouTube
cd ../..
scripts/build-ipa.sh     # build/Lily.ipa, unsigned
scripts/lint.sh          # the lint CI runs
```

Or open `Lily.xcodeproj` and run it on the iPhone or iPad simulator. Last.fm needs an [API account](https://www.last.fm/api/account/create): put its key and secret in `Config/Secrets.xcconfig` as `LASTFM_API_KEY = …` and `LASTFM_API_SECRET = …`.

Every release is built by [GitHub Actions](.github/workflows/release.yml) from main, never on anyone's computer. To check a download came from there, run `gh attestation verify Lily.ipa --repo Visxoz/Lily-ios --signer-workflow Visxoz/Lily-ios/.github/workflows/release.yml`.

</details>

## Licence

Lily for iPhone and iPad is a port of [Lily for Windows](https://github.com/Visxoz/lily) and, like it, free software under the [GNU General Public License, version 3](LICENSE).

Lyrics come partly from [Better Lyrics](https://github.com/better-lyrics/better-lyrics)' lyrics hub. Thanks to Better Lyrics for it. Headphone corrections come from [AutoEq](https://github.com/jaakkopasanen/AutoEq).

The parts of music videos and episodes Lily skips come from [SponsorBlock](https://sponsor.ajay.app), whose data is shared under [CC BY-NC-SA 4.0](https://creativecommons.org/licenses/by-nc-sa/4.0/). Thanks to its volunteers.

**Block AI music** in **Settings ▸ Playback** uses the list of AI artists from [spotify-ai-blocker](https://github.com/CennoxX/spotify-ai-blocker), which includes [loved.music](https://loved.music)'s AI Artists list under CC BY 4.0. Thanks to both.

The optional [Automix models](https://github.com/Visxoz/Lily-ios/releases/tag/models-v1) include [Beat This!](https://github.com/CPJKU/beat_this) by Francesco Foscarin, Jan Schlüter and Gerhard Widmer (CPJKU), whose model is shared under the MIT licence, converted for Core ML. Thanks to its authors.

Automix checks for vocals on the CPU with [EfficientSED FMN10](https://github.com/theMoro/EfficientSED/releases/tag/v0.0.1) and uses [Open-Unmix HQ](https://zenodo.org/records/3370489) for uncertain passages. Lily downloads and compiles the Core ML models on your device when you request them. See the [model notes](docs/automix/README.md) and the [EfficientSED](docs/automix/LilyEvents-LICENSE.txt) and [Open-Unmix](docs/automix/LilyVocals-LICENSE.txt) licences.

<br>

<div align="center">
<sub>Not affiliated with, endorsed by or connected to YouTube or Google. YouTube Music is a trademark of Google LLC.</sub>
</div>
