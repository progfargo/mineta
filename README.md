# mineta

An Android app for taxi drivers. It tells you where to wait for the next call,
and where passengers are likely to set off at this hour. Made by
[ionova.net](https://ionova.net).

<p>
  <img src="docs/hotspots.png" width="300" alt="Hotspots: where passengers are likely to set off at this hour">
  <img src="docs/waiting-spots.png" width="300" alt="Three waiting spots near a tapped point, with the way to park">
</p>

## What it does

1. **Suggests the best waiting spots.** Tap a point on the map and mineta
   finds up to three spots nearby that are quickest to leave in any direction,
   and tells you which way to park. Dispatch systems usually give a call to the
   driver with the shortest pickup time, so a spot you can leave quickly
   improves your chances of the next one. A spot opens the route in Google Maps.
2. **Predicts where the fares come from.** The map is painted by how likely a
   passenger is at the current hour: restaurants and bars at night, offices
   when they empty in the evening, stations and piers through the day,
   densely built quarters in the morning. A score line shows the value where
   you stand or at the point you tapped.
3. **Keeps your own experience.** Save the corners that pay off under
   Favorites. Each saved point shows how far it is and the hours it is busy,
   and the ones worth driving to now come first.

## Who it is for

Any taxi driver, but above all drivers who are new to the job or to the city:
the knowledge of where to wait and when, which an experienced driver carries in
their head, is on the screen from the first day, and Favorites lets them build
up their own.

## How to use it

- Open the app: the map shows the density at this hour. The first time in a
  city, its data is downloaded; the app says so and the map fills in when it
  is ready.
- Tap a point where you want to work, then the **car** button: three waiting
  spots appear, the best one blue. Tap a spot, then **Return immediately** or
  **Return listening for calls** (avoids motorways) to drive there with Google Maps.
- Tap the **+** button to save the tapped point under Favorites. The **eye**
  button shows your saved points on the map; the **cloud** button shows the
  rain radar.
- **API Log** lists what the app downloaded and any errors from the servers.

There is no account and no server: everything is computed and stored on the
phone.

## The first start in a new region

mineta is not tied to one city: it works wherever OpenStreetMap has data. The
first time it is opened in a region, it looks up the province around you and
prepares that province's data on the phone, from public Overpass servers:

1. **The province:** its name and borders.
2. **Islands no road reaches**, so that no waiting spot is suggested on them.
3. **Places in ten categories:** offices, rail stations, ferry piers, hotels,
   sights, shopping malls, nightclubs, restaurants, bars and cafés, one request
   every 10 seconds. The density map appears when these are in, usually within
   a few minutes.
4. **Buildings**, tile by tile, 10 seconds apart. Each tile is drawn as soon as
   it arrives; a large province such as Istanbul takes about 200 tiles, so half
   an hour or more. If the app is closed midway, it goes on from the next tile.

So expect to wait a little on the first start: the map fills in step by step.
Meanwhile the status bar says the province is being prepared, and each step
shows under **API Log**. The public Overpass
servers are sometimes busy; the app then waits and tries again by itself.
After that, the data is kept on the phone and fetched again a year later.
Road data for the waiting-spot search is fetched the first time you search
around a point and kept for 30 days; map tiles load as you move the map.

## Tools and data

- [Zig](https://ziglang.org) 0.17.1, [LVGL](https://lvgl.io) for the user
  interface, [SDL3](https://libsdl.org) for the window and input,
  [SQLite](https://sqlite.org) for storage, and a small Java layer for
  Android's network, location and share sheet.
- Zig reads C headers directly, so LVGL, SDL3 and SQLite (long-lived, proven
  C libraries) are used as they are, with no hand-written bindings or wrapper layer in
  between. The Zig build compiles them from source; a few hundred lines of C
  cover what Zig cannot reach directly, such as LVGL's animation structs.
- Map data from [OpenStreetMap](https://www.openstreetmap.org), fetched by the
  phone from public [Overpass API](https://overpass-api.de) servers: places in
  ten categories, buildings, islands no road reaches (left out), and roads for
  the waiting-spot search. Map tiles from OpenStreetMap, rain radar from
  [RainViewer](https://www.rainviewer.com).
- A city is downloaded once and again a year later; road data is kept for 30
  days. The model has no traffic, dispatch or competition data. The hours are
  read on the phone's own clock and time zone.

## Installing

mineta is not on Google Play yet. Until it is, install it from the APK. It
needs Android 7.0 or later on a 64-bit ARM phone (arm64-v8a), which covers
almost every phone sold in recent years.

1. On the phone, open the **Releases** page of this repository and download
   the latest `mineta-<version>.apk` (for example `mineta-0.1.apk`).
2. Open the downloaded file. Android asks to allow installing apps from that
   source (*Install unknown apps*) the first time.

**Updates:** install the newer APK over the old one; your saved points are
kept.

On the first start the app asks for the location permission: the map shows
where you are and the city is looked up from it. It needs an internet
connection to download a city's data, the road data for a search and the map
tiles.

## Building

Requirements: Zig 0.17.1, the Android SDK with NDK 28.2.13676358, and JDK 17.
LVGL, SDL3 and SQLite are fetched and built by the Zig build system.

```sh
cd mineta
android/build_native.sh               # libmain.so and libSDL3.so for arm64-v8a
cd android && ./gradlew assembleDebug # app/build/outputs/apk/debug/mineta-<version>-debug.apk
```

`android/local.properties` holds the SDK path (`sdk.dir=...`).
`./gradlew assembleRelease` writes `app/build/outputs/apk/release/mineta-<version>.apk`,
signed when `~/.config/mineta/signing/keystore.properties` exists. The version
is `versionName` in `android/app/build.gradle`; the app shows it under the FAQ.

## Tests

```sh
cd mineta
zig build test     # unit tests
zig build uitest   # headless UI test on the desktop, with a fake network
```

`MINETA_SHOT=<folder> zig build uitest` also saves screenshots.

## License

Copyright © 2026 [ionova.net](https://ionova.net). All rights reserved.

The source code is published for reference; it is not released under an
open source license. The APK on the Releases page
is free to install and use. The bundled fonts keep their own licenses: see
`mineta/assets/Montserrat-OFL.txt` and `mineta/assets/FontAwesome-LICENSE.txt`.

Built with [Claude Code](https://claude.com/claude-code). I defined the
features and requirements, chose the tools (Zig, LVGL, SDL3, SQLite),
reviewed the results and tested the app; Claude wrote most of the code.
