# Epom + Prebid Mobile — reference apps

Two small apps, one iOS and one Android, that sell in-app inventory through **Epom Ad Server** using
header bidding. Each opens on a menu of ten formats — two Prebid-rendered banners, in-banner video,
native, a full-screen interstitial (video and image), a rewarded video and a rewarded playable, and
two banners handed to Google to render — plus a Settings screen for pointing the app at your own server without
rebuilding it.

They are meant to be read as much as run: the code for each format is one short method, and copying
that method into your own app is the whole integration.

**They ship pointed at a live server.** The defaults are Epom's own Prebid Server (`pbs.eashb.com`)
and a test network, so a fresh clone fills on the first launch with nothing to configure. Point them
at your own once you have seen it work.

## What is actually going on

**There is no Epom SDK in these apps, and there does not need to be.** Epom is reached server side,
as a bidder, by the `epom_as` adapter inside Prebid Server. The app only ever talks to two things:

```
   your app
      │
      ├── Prebid Mobile SDK ──► Prebid Server ──► epom_as adapter ──► your Epom deployment
      │                                        └─► other bidders
      │        returns a bid and targeting keys, not (usually) a creative
      │
      └── Google Mobile Ads SDK  ──► Google Ad Manager / AdMob
               renders whichever wins: the Prebid bid, or Google's own demand
```

Two different integrations live in these apps, and the menu is split between them:

- **Prebid renders** (the first eight screens). The Prebid Mobile *rendering API* fetches the bid
  **and draws the winning creative itself** — banner, video, native, full-screen, rewarded. No
  Google, no line items; these fill the moment the slot ids are right.
- **Google renders** (the last two, hidden until you name an ad unit in Settings). The *original API* fetches a bid and writes its price into a
  Google ad request as key-value targeting. Google then decides: if a line item matches those keys
  and beats its own demand, the Prebid creative renders; otherwise Google serves its own. Google is
  not a "fallback" here — it is the ad server, and Prebid is one more source of demand inside it.

## What it looks like

| The menu | Prebid renders a banner | …and a native ad |
|---|---|---|
| ![The format menu](docs/screenshots/01-menu.png) | ![An MREC drawn by Prebid](docs/screenshots/02-mrec.png) | ![A native ad drawn by the app](docs/screenshots/03-native.png) |

Rewarded is the one worth looking at twice. Both screens below are held open — there is no close
button anywhere on them, because the ad is not finished being earned. The video earns it by playing
out; the playable earns it when the creative says so, and only then does the ✕ appear.

| Rewarded video, counting down | Rewarded playable, mid-game | The reward is earned, and it can be closed |
|---|---|---|
| ![A rewarded video playing, with a countdown and no close button](docs/screenshots/04-rewarded-video.png) | ![A playable ad running, with no close button](docs/screenshots/05-rewarded-playable.png) | ![The playable's end card, now with a close button](docs/screenshots/06-reward-earned.png) |

<img src="docs/screenshots/07-settings.png" alt="The settings screen" width="260" align="right">

Settings is the other half of the idea. The server, the account and every slot id are editable on
the device, so one build can be pointed at your own Prebid Server without touching Xcode or Gradle —
and *Reset* puts the repository's values back.

Every ad screen also keeps a running log of what it asked for and what came back: the slot id it
sent, what the server answered, and who drew the creative. That is most of the value of these apps —
when a bid does not fill, the screen says at which step it stopped.

<br clear="all">

## Quick start

```bash
# iOS — needs XcodeGen (brew install xcodegen)
cd ios && xcodegen generate && open EpomPrebidDemo.xcodeproj      # ⌘R

# Android — needs the SDK path in local.properties
echo "sdk.dir=$HOME/Library/Android/sdk" > android/local.properties
cd android && ./gradlew :app:installDebug
```

Open any of the first eight screens and an ad fills. The two green "Google renders" screens stay
empty until you set up line items — that is expected, and the section below says why.

## Everything you have to change

One file per platform, and nothing outside it:

| | |
|---|---|
| iOS | `ios/EpomPrebidDemo/Config.swift` |
| Android | `android/app/src/main/res/values/strings.xml` |

Each holds the same values, and each ships filled in with the live demo server so you can see it work
before changing anything. **You do not have to rebuild to change them:** the Settings screen, reached
from the menu, writes over every value on the device and survives a restart; *Reset* puts the
built-in ones back. The one exception is the Google **application id** — the Mobile Ads SDK reads it
while the app starts, before any of this app's code runs, so it can only be set at build time.

| | What it is |
|---|---|
| **Prebid Server URL + account id** | Where the auction runs. The defaults are `https://pbs.eashb.com/openrtb2/auction` and the `n2494` test network. Include the full path. On an Android emulator the host machine is `10.0.2.2`, not `localhost`. |
| **The `configId`s** — one per slot | **Not** an Epom placement key. See below — this is the part everyone gets wrong. |
| **The fill reporter address** | Optional. Where the app says who filled each slot — see [Reporting who filled the slot](#reporting-who-filled-the-slot). Empty means it says nothing. |
| **Google application id + two ad unit ids** | Only for the two Google-rendered screens. |

### The part everyone gets wrong: `configId` is a server-side id

Unlike Prebid.js, **Prebid Mobile does not send bidder parameters from the app.** The SDK puts the
`configId` into `imp.ext.prebid.storedrequest.id` and stops there. Everything else — which bidders to
call and with what parameters — is resolved on the Prebid Server from a *stored request* under that
id.

So the Epom serving host and placement key never appear in the app at all. They live on the server:

```json
{
  "id": "your-stored-request-id-300x250",
  "banner": { "format": [ { "w": 300, "h": 250 } ] },
  "ext": { "prebid": { "bidder": { "epom_as": {
    "host": "ads.example.com",
    "placementKey": "the-placement-key-from-the-invocation-code-tab"
  } } } }
}
```

Put one of those per ad slot in your Prebid Server's stored-imp store, and give the app the `id`.
A full-screen slot carries **no size** — the ad fills the screen, so the SDK supplies the dimensions
and the stored request omits `banner`:

```json
{
  "id": "your-stored-request-id-rewarded",
  "ext": { "prebid": { "bidder": { "epom_as": {
    "host": "ads.example.com",
    "placementKey": "the-full-screen-placement-key"
  } } } }
}
```

Getting the id wrong is quiet: the SDK reports *"Prebid server does not recognize Config Id"* and the
slot simply never bids.

### Rewarded: the creative signals when the reward is earned

A rewarded slot is marked on the server (Epom does this per slot), which puts a `rwdd` block in the
bid that tells the SDK to hold the ad until the reward is earned and then show a close button rather
than closing on its own. A **video** counts as earned when it finishes. A **playable** counts when its
creative says so, by navigating to a fixed URL the SDK matches exactly:

```js
// in the playable's HTML, once the user has done the thing
location.href = 'epom://reward';
```

The demo's rewarded screens grant the app's own reward from `onUserEarnedReward`
(`rewardedAdUserDidEarnReward` on iOS), and say whether the bid described a reward of its own — the bid
*describes* a reward, the app *grants* it.

### One more stored request: the account

Prebid Mobile also sends the **account id** as a stored request of its own — `ext.prebid.storedrequest.id`
at the top of every bid request. Your Prebid Server needs a document filed under it, and it is worth
one thing beyond naming the account:

```json
{
  "id": "your-account-id",
  "ext": { "prebid": { "targeting": {
    "includewinners": true,
    "includebidderkeys": true
  } } }
}
```

**Without the `targeting` block nothing renders.** The rendering API marks a bid as the winner only
when it carries `hb_pb` and `hb_bidder`, and Prebid Server writes those only when the request asks for
them. Putting the flags on the account means every request gets them and an unmodified app renders;
the alternative is setting `includeWinners` / `includeBidderKeys` on the SDK in each app.

You also need the `epom_as` bidder enabled in whichever Prebid Server you point at, a **Prebid Cache**
configured (the rendering API caches creatives for display — without it a good bid answers *"no
winning bid in the bid response"*), and, for the two Google screens, a line item keyed on Prebid's
targeting.

### Which screens need which

| Screen | Renders | Needs a Google ad unit | Needs a line item |
|---|---|---|---|
| MREC 300x250 — Prebid renders | Prebid | no | no |
| Mobile banner 320x50 — Prebid renders | Prebid | no | no |
| In-banner video | Prebid | no | no |
| Native | Prebid | no | no |
| Interstitial video | Prebid | no | no |
| Interstitial image | Prebid | no | no |
| Rewarded video | Prebid | no | no |
| Rewarded playable | Prebid | no | no |
| MREC 300x250 — Google renders | Google | yes | yes |
| Mobile banner 320x50 — Google renders | Google | yes | yes |

The last two are not on the menu until Settings names an ad unit for them. Without one they reach
nothing and show nothing, and an entry that can only disappoint teaches the reader the wrong lesson
about the integration. Name a unit and they appear; if they then stay empty while the others fill,
the app is working and the Google line items are what is missing.

The two 320x50 screens ask for the same slot. That is the point of the pair: one bid, rendered two
ways, so the difference between the paths is the only thing that varies.

## Reporting who filled the slot

Neither server knows how a slot ended. The Prebid Server hands over a bid and never hears what became
of it, and Google answers inside the app. So the app is the only place that can tell Epom whether the
slot went to Google, to a partner, to one of your own campaigns or to nobody — and that is what
Epom's **Header Bidding report** is made of.

`FillReporter` does it. It is one file per platform, with no dependency beyond the two SDKs you
already have:

| iOS | Android |
|---|---|
| [`FillReporter.swift`](ios/EpomPrebidDemo/FillReporter.swift) | [`FillReporter.kt`](android/app/src/main/java/com/epom/prebiddemo/FillReporter.kt) |

Copy it into your app and change the package name. It needs Epom Ad Server release 160 or later. Then:

**1. Start it once, at launch**, with the address from Epom: open the header-bidding tag, **Code**
tab, *In an app*.

```swift
FillReporter.start("https://ads.example.com/eas/r/AbC123.json")
```
```kotlin
FillReporter.start(this, "https://ads.example.com/eas/r/AbC123.json")
```

**2. Rendering API: wrap the event handler.** Pass the Google handler you already use, or just the
sizes when Google is not involved.

```swift
BannerView(configID: id, eventHandler: FillReporter.banner(id, handler: GAMBannerEventHandler(adUnitID: unit, validGADAdSizes: sizes)))
BannerView(configID: id, eventHandler: FillReporter.banner(id, sizes: [CGSize(width: 300, height: 250)]))
InterstitialRenderingAdUnit(configID: id, eventHandler: FillReporter.interstitial(id))
RewardedAdUnit(configID: id, eventHandler: FillReporter.rewarded(id))
```
```kotlin
BannerView(this, id, FillReporter.banner(id, GamBannerEventHandler(this, unit, AdSize(300, 250))))
BannerView(this, id, FillReporter.banner(id, AdSize(300, 250)))
InterstitialAdUnit(this, id, formats, FillReporter.interstitial(id))
RewardedAdUnit(this, id, FillReporter.rewarded(id))
```

A full-screen ad needs one more line: call `FillReporter.displayed(id)` when it opens. That is
`interstitialWillPresentAd` / `rewardedAdWillPresentAd` on iOS and `onAdDisplayed` on Android. A
banner on Android needs a `BannerViewListener`, even an empty one: without it the SDK does not say
that the ad was shown.

**3. Original API: watch the Google banner**, right before every load.

```swift
FillReporter.watch(banner, slotId: id, request: request)
banner.load(request)
```
```kotlin
FillReporter.watch(adView, id, request)
adView.loadAd(request)
```

**4. An ad your app draws itself**, such as native, is reported by hand once it is on screen:
`FillReporter.prebidRendered(id, targeting)`.

`id` is the slot id Epom gave you (`n2494-6`). It is the `configId` too, unless your own Prebid Server
stores the slot under another name.

What each answer is reported as:

| On screen | Reported as | Price |
|---|---|---|
| One of your own Epom campaigns, as a Prebid bid or as the creative of a Google line item | `SELF` | the bid |
| A partner's bid | the partner's Prebid name | the bid |
| A Google Ad Manager line item | `ADSERVER` | — |
| Google's own demand (AdX, AdSense) | `ADSERVER_BACKFILL` | what Google tells the app, when the ad unit shares it |
| Nothing: Google had no ad and Prebid had no bid | `UNFILLED` | — |

Three things to know before you compare numbers:

- **A Google banner is reported about 10 seconds after it appears.** That is how long it may still turn
  out to be Epom's own ad inside a line item, or tell its price. If the app goes to the background
  sooner, it is reported right then.
- **A full-screen ad Google wins is always `ADSERVER`.** The event handlers do not pass on which part
  of Google it came from.
- **Without Google in the app nothing is reported as unfilled.** With no bid there is nothing on
  screen, and no second ad server that said no.

Every ad screen here logs `Fill reported: …` as it happens, so you can check the whole path on a
device. In your own app, set `FillReporter.onReport`.

## How the project is laid out

Each platform is one thin app over its SDK. The files worth reading:

| iOS | Android | What it is |
|---|---|---|
| `Format.swift` | `Format.kt` | The nine screens: title, what each asks for, which `configId` carries it |
| `AdViewController.swift` | `AdActivity.kt` | One short method per format — this is the integration |
| `Config.swift` | `res/values/strings.xml` | The one file you edit |
| `FillReporter.swift` | `FillReporter.kt` | Tells Epom who filled each slot. Copy it whole |
| `Settings.swift` | `Settings.kt` | On-device overrides, so you needn't rebuild to repoint the app |

The iOS project file is generated from `project.yml` by
[XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`), so the repository holds a
readable manifest instead of a thousand lines of `pbxproj`.

## Things that will bite you

**Start the ad slots only after the Prebid SDK reports it is initialised.** `initializeSdk` is
asynchronous; an ad unit built before it finishes sends its request and never receives the answer, so
the network traffic looks perfect while the screen stays empty. Do not hang the load off that callback
alone either — it fires once per process, so a recreated activity would show nothing. Both paths are
in `AdActivity` / `AppDelegate`.

**A full-screen creative has no size, but the rendering API still wants one it can scale to.** The
stored request omits `banner`; the SDK sends the screen size. On the server side a fixed-size creative
(a 300×250 image on a full-screen slot) must not be size-matched out — it is scaled to fill. Epom's
`epom_as` path handles this for Non-standard placements.

**The sample Google ad unit in most tutorials is dead.** `/6499/example/banner` appears in every older
Google guide and returns nothing but no-fill (`Ad failed to load : 3`). Use
`/21775744923/example/adaptive-banner`.

**iOS uploads are rejected without a privacy manifest.** App Store Connect checks for one before a
human ever sees the build — TestFlight included — so `PrivacyInfo.xcprivacy` ships here. It declares
what this app's own code does and nothing more: the SDKs carry their own, and Xcode merges them into
the privacy report. Its `NSPrivacyTrackingDomains` is deliberately empty, because the server this app
talks to is chosen per install. In an app of your own, fill it carefully — iOS blocks every domain
listed there while tracking is denied, so an ad server named in it stops answering for anyone who
declines the prompt.

**Two things App Store Connect asks for that are already answered here.** `ITSAppUsesNonExemptEncryption`
is set to false — true, and it stops the export-compliance question appearing on every upload — and
`DEVELOPMENT_TEAM` is an empty slot in `project.yml`: put your Apple Developer Team ID in it, or pick
the team once in Xcode under Signing & Capabilities. The bundle id the project builds is
`com.epom.EpomPrebidDemo`; register that identifier before creating the app record, because App Store
Connect will not let you type one it has never seen.

**On the Android emulator the host is `10.0.2.2`, not `localhost`**, and a local HTTP server needs
`android:usesCleartextTraffic="true"` in the manifest — deliberately not committed here.

**Kotlin 2.3.0 or newer.** `play-services-ads` 25.x ships metadata compiled with Kotlin 2.3, and an
older Kotlin plugin fails the build with *"Module was compiled with an incompatible version of
Kotlin"* pointing at Google's jar. It reads like a Prebid problem and is not one.

**`AD_ID` permission on Android.** Without
`<uses-permission android:name="com.google.android.gms.permission.AD_ID" />` Google Play Services
withholds the advertising id, and every server-side frequency cap silently stops applying.

**The ATT prompt on iOS.** It cannot be shown before the first frame, which is why it is requested in
`applicationDidBecomeActive` rather than at launch. Declining is not a failure: iOS returns an
all-zero advertising id, the SDK sends the vendor id (`device.ext.ifv`) in its place, and capping
keeps working on that instead.

**Both SDKs export a `BannerView`.** Swift refuses to choose and fails with *"ambiguous for type
lookup"*. Qualify Google's with the module: `GoogleMobileAds.BannerView`.

**`findPrebidCreativeSize` after a Google-rendered ad loads.** Google renders a Prebid winner in a
frame sized for the *line item*, not for the creative. Skip this call and a 300×250 arrives in a
320×50 hole, cropped. Both apps call it in their Google load callback.

## Handing them to testers

These are reference apps, so they go to people through TestFlight and a Play testing track rather
than the public stores — [RELEASING.md](RELEASING.md) is the step-by-step, including why the store
is the wrong door for an app like this.

## Licence

[Apache 2.0](LICENSE), same as Prebid Mobile.
