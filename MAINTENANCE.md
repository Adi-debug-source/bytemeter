# Maintenance

How to keep Bytemeter building, and how to release it. Its only claim is that
its figures match what the network interfaces carried, so the self-test
comes first and the release steps exist to make sure a stranger gets the same
app you tested.

| When you are | Read |
|---|---|
| changing the code | [Before anything else](#before-anything-else), [How it fits together](#how-it-fits-together), [The menu](#the-menu), [Measuring](#measuring) |
| releasing | [A release at a glance](#a-release-at-a-glance), then [The version](#the-version), [Checks before a release](#checks-before-a-release), [Cutting a release](#cutting-a-release), [After a release](#after-a-release), [Homebrew](#homebrew) |
| touching the icon, the fonts or the README's pictures | [The icon](#the-icon), [The dashboard's fonts](#the-dashboards-fonts), [Screenshots and clips](#screenshots-and-clips) |
| working on the installed app | [The login item](#the-login-item), [Where things live on an installed Mac](#where-things-live-on-an-installed-mac) |
| wondering whether something is a bug | [Known limits](#known-limits) |

## Before anything else

```bash
swift build -c release
swift run -c release BytemeterSelfTest
```

Both need only the Xcode Command Line Tools, not full Xcode. The self-test is a
plain executable rather than an XCTest target because XCTest cannot be resolved
with the Command Line Tools alone. It prints how many checks ran and exits
non-zero if any failed. Run it after any change.

A few `ld: warning: search path ... not found` lines under the command line
tools are harmless: they name two folders that only exist with full Xcode, once
for each product linked.

## How it fits together

| Part | Does |
|---|---|
| `Sources/BytemeterCore` | the engine: counting, the database, the totals and the menu's wording. No AppKit, so another platform could use it untouched |
| `Sources/BytemeterDashboard` | the dashboard page and its CSV export: the figures, the HTML, the styles, the charts and the embedded fonts. Foundation and the engine only, so the self-test can check the page |
| `Sources/Bytemeter` | the macOS app: menu bar, sampling, per-app usage, Preferences |
| `Sources/BytemeterSelfTest` | the checks, one file per subject, with the shared helpers and fixtures in `Harness.swift` |
| `VERSION` | the version and build number, and the only place either lives |
| `Scripts/Info.plist` | template for the app's `Info.plist` |
| `Scripts/Bytemeter.entitlements` | the one permission the app is signed with: Location Services, for the Wi-Fi network name |
| `Scripts/bytemeter.plist` | template for the LaunchAgent that starts it at login |
| `Resources/AppIcon.icns` | the icon, committed as a binary |
| `Resources/Fonts/` | the dashboard's two fonts, their licences, and a README on where they came from |
| `Scripts/make_fonts.py` | writes `Sources/BytemeterDashboard/DashboardFonts.swift` from those fonts |
| `Scripts/make_demo_db.py` | makes the synthetic database the README images come from |
| `Scripts/snapshot.swift` | renders a page to a PNG: the dashboard for the README images, and the pages in `docs/art` |
| `Scripts/menu_shots.swift` | takes the README's picture of the menu from the real app in demo mode |
| `Scripts/make_clips.sh` | makes the README's two clips from the synthetic month |
| `Scripts/make_art.sh` | draws the README's hero and the social preview from the pages in `docs/art` |
| `Scripts/measure_idle.sh` | measures the running app's processor time and memory while idle (see Measuring) |
| `docs/` | the guide, the accuracy and how-it-works pages the README links to, and the icon |
| `docs/screenshots/` | the README's pictures and clips (see Screenshots and clips) |
| `docs/art/` | the two pages the hero and the social preview are drawn from |
| `docs/github/` | the social preview, uploaded by hand in the repository's settings |
| `install.sh` | builds the app, and installs, updates or removes it |
| `Formula/bytemeter.rb` | the Homebrew formula, pointed at the latest tag (see Homebrew) |
| `.github/workflows/test.yml` | CI: the fonts check, the build, the self-test, the demo dashboard, the demo script's refusal of the real data folder, the scripts and formula parse, and the bundle from a clean clone |
| `.github/ISSUE_TEMPLATE/` | the issue form for a figure that looks wrong, and the link for reporting a vulnerability privately |
| `CONTRIBUTING.md` | how to check a figure, report a gap and send a change, and what a pull request needs |
| `CHANGELOG.md` | what each release changed |

`./install.sh --help` lists its options. `--dry-run` works with all of them and
says exactly what would happen, with full paths, without changing anything.

## The menu

Short on purpose: Data used, four period rows, one line about the month, Top Apps Today, then the commands. Everything else is on the dashboard. Tokenmeter's menu follows the same pattern and copies `Sources/Bytemeter/MenuRows.swift`.

- **The period rows are standard menu items; every other row is a drawn view.** AppKit gives a view in a menu item no key events, so a drawn period row could not be chosen with Return; tested on macOS 27 on 21 November 2026, which is why they are standard items. Each period row's figure sits at a right tab stop (`MenuRows.period`). AppKit keeps its shortcut column to the right of a standard item's title, so the figures end about 30 points short of the ⌘D column, and the drawn rows end theirs on the same edge (`MenuRows.figureColumn`). The rows that only inform stay views because AppKit draws a disabled item grey whatever its title's colour.
- **The periods are Today, Last 7 days, Last 30 days and All time**, Tokenmeter's four, for the rows and the right-click cycle alike. `StatusMode(saved:)` maps the week and month that 1.3.1 and earlier saved to the last 7 and 30 days.
- **The cap's colours** are decided in the engine (`CapLevel`) and drawn in `MenuRows`, where `amber` and `red` each hold a light and a dark value that read at better than 5 to 1 on the menu bar. The colour is never the only sign: red is bold too, and the tooltip, which VoiceOver reads, gives the percentage.
- **Plain process names** live in `ProcessNames`, in the engine. A name goes in only if it is true for every app behind the process: the WebKit networking process serves Mail too, so it is 'Web content (WebKit)', not Safari. Anything not listed keeps its own name.
- **The menu's figures are checked through `MenuModel`**, without opening a menu: the cap line in place of the projection, the warning when recording stops, the apps by download. Its wording and layout are not checked: after a change, open it and look.

## Measuring

A change that claims to make Bytemeter faster or lighter shows it with these two, run before and after:

```bash
swift run -c release BytemeterSelfTest --measure
Scripts/measure_idle.sh
```

1. `--measure` times the engine's repeated work on 90 days of minute rows: a reading, reading the interface counters, the menu bar figure in each of its four modes, a per-app write, the menu, the dashboard and opening the database. Each line is a median. It checks nothing and is no part of the gate.
2. `Scripts/measure_idle.sh` starts the built app with a home folder of its own, holding a demo database, watches it for two minutes and prints its processor time, that of the `nettop` runs it starts, and its memory. A second Bytemeter item shows in the menu bar while it runs. It takes its own lock and counts into its own file, so the installed app and its data are left alone, and it removes what it made. `--mode` picks the menu bar figure, `--live-speed` switches the live speed on, and `--binary` points it at another build, which is how an older version is measured for comparison.

For the figures to be comparable, run both on a quiet Mac. The idle figures of each release are in the CHANGELOG.

## The version

`VERSION` holds both numbers:

```
VERSION=X.Y.Z
BUILD=N
```

`install.sh` writes them into `CFBundleShortVersionString` and
`CFBundleVersion` when it builds the app. Nothing the build reads carries a
version anywhere else. The formula's url and the CHANGELOG heading name a
release, and both are updated as part of it, below.

To bump it:

1. Change `VERSION`: a fix moves the last number, a new feature the middle one.
2. Add one to `BUILD`, whatever `VERSION` did. It only ever goes up.
3. Commit with the version as the message, for example `Bytemeter X.Y.Z`.
4. The tag is the same number with a `v` in front: `vX.Y.Z`. It goes on the
   last commit of the release, the one that dates the CHANGELOG heading, which
   can come after the version commit.

## The icon

`Resources/AppIcon.icns` is the only copy of the design. The code that drew it
was a one-off and no longer exists, so it cannot be regenerated from this
repository. Do not redraw it to 'rebuild' it: a redraw is a different icon.
If a generator is ever written, it has to reproduce this file before it
replaces it, checked by eye at 32 and 1024 pixels.

Its SHA-256 is
`bad99db08f583a0a0a41614f3e98b0e9f527fe764dc6f8f5b2087848648d4f2d`. It holds
the 32, 64, 256, 512 and 1024 pixel sizes, and macOS scales the others from
those. On 16 October 2026 each size was converted from the colour profile of
the display it was drawn on, which the file carried under that display's
name, to sRGB, with `sips --matchTo` and `iconutil`; only the conversion
changed the pixels, and that is the one change the rule above allows.

## The dashboard's fonts

The dashboard sets its big figure and its headings in Fraunces and everything
else in Inter Tight, the same pair Tokenmeter uses. Every column of figures is
Inter Tight, because it has tabular figures and this Fraunces does not. Both
are SIL Open Font License 1.1. They live in `Resources/Fonts/` with their
licences, `OFL-Fraunces.txt` and `OFL-InterTight.txt`, and a README saying
where they came from and how to refresh them.

They reach the page through
`Sources/BytemeterDashboard/DashboardFonts.swift`, which holds them as base64
inside `@font-face` rules. The page carries them, so it still makes no network
requests. That file is generated, never edited by hand, and committed, so
building never needs Python. After changing a font:

```bash
python3 Scripts/make_fonts.py
```

then commit the Swift file with the font. `python3 Scripts/make_fonts.py
--check` changes nothing and fails if the two disagree; CI runs it.

`install.sh` copies both licences and the README into the app's
`Contents/Resources/Fonts/`, and will not build the app if one is missing.

## The login item

`install.sh` writes `Scripts/bytemeter.plist` to
`~/Library/LaunchAgents/io.github.adi-debug-source.bytemeter.plist`. The label
is the same however Bytemeter was installed. Five things here are easy to get
wrong:

1. **`KeepAlive` is `SuccessfulExit: false`, not `true`.** launchd starts the
   app again after a crash but not after a clean exit. With a plain `true`,
   Quit never stuck: launchd started it again within seconds. Quitting from
   the menu, and a second copy stepping aside because one is already running,
   both exit with status 0. Anything that makes either exit non-zero brings
   the old bug back, and a second copy would then be retried every ten
   seconds for as long as the first one runs.
2. **Reload with `bootout` and `bootstrap`, never `kickstart`.** launchd
   caches the code signature it registered for the path, and an ad hoc
   signature changes on every build, so a kickstart launches the new binary
   against the old signature and the kernel kills it.
3. **Stop it with `bootout`, not `kill`.** While launchd holds the job, a
   killed copy counts as a crash and is started again.
4. **Paths are absolute.** launchd does not expand `~`, so the template says
   `__HOME__` and `install.sh` fills it in. It also checks that the template
   and the script agree on where the app and the log live.
5. **Errors go to `~/Library/Logs/Bytemeter/bytemeter.err`**, which survives a
   reboot, unlike `/tmp`.

## Where things live on an installed Mac

| What | Where |
|---|---|
| the app | `~/Applications/Bytemeter.app` |
| the login item | `~/Library/LaunchAgents/io.github.adi-debug-source.bytemeter.plist` |
| the data | `~/Library/Application Support/Bytemeter/`: `bytemeter.db` and its WAL files, `bytemeter.lock`, `dashboard.html`, `bytemeter_export.csv` |
| the error log | `~/Library/Logs/Bytemeter/bytemeter.err` |

`./install.sh --uninstall` stops the app and moves the app and the login item
to the Bin. It never touches the data or the log.

## A release at a glance

The order matters, and each step has its own section below.

1. Bump `VERSION` and `BUILD`, and commit with the version as the message.
2. Run the checks before a release.
3. Date the CHANGELOG heading and commit that.
4. Tag that last commit and push `main` and the tag.
5. Create the GitHub release from the tag, with notes and no files.
6. Point the formula at the new tag and its checksum, commit and push.
7. Install it as a stranger would, through Homebrew, check the version and audit the formula.

## Checks before a release

1. The self-test passes, and `python3 Scripts/make_fonts.py --check` says the
   fonts match.
2. `bash -n` on `install.sh` and each script in `Scripts/`, and `ruby -c Formula/bytemeter.rb`, are clean, and so is
   `shellcheck install.sh` if you have it.
3. `./install.sh --dry-run` prints the paths you expect.
4. A fresh clone builds the app from cold. This is the step that proves a
   stranger gets an app and not a bare binary:

   ```bash
   dir="$(mktemp -d)"
   git clone . "$dir/bytemeter"
   "$dir/bytemeter/install.sh" --bundle-only "$dir/out"
   codesign --verify --deep --strict "$dir/out/Bytemeter.app"
   plutil -p "$dir/out/Bytemeter.app/Contents/Info.plist"
   ```

   The last line should show the version in `VERSION`.
5. `./install.sh` on your own Mac, then, in this order:
   1. Bytemeter is in the menu bar, and `pgrep -lf Bytemeter.app` shows one
      copy.
   2. Stand in for a crash while launchd is running it:
      `pkill -9 -f 'Bytemeter.app/Contents/MacOS/Bytemeter$'`. launchd should
      start it again within about ten seconds, with a new pid.
   3. Quit it from its menu and wait half a minute. It should stay quit:
      `pgrep` finds nothing, and
      `launchctl print gui/$UID/io.github.adi-debug-source.bytemeter` still
      lists the job.
   4. Open it again from `~/Applications`. The dashboard opens from its menu.

   A copy opened by hand is not launchd's, so it is not restarted after a
   crash until the next login. That is why the crash check comes first.
6. `CHANGELOG.md` has a section for the new version, headed with the version
   and the day it is tagged, as in `## 1.0.0, 6 October 2026`. Until the tag
   exists the heading says `not yet released` in place of the day, and changes
   not yet given a version sit under `## Unreleased`.
7. CI is green for the commit you are about to tag.

## Cutting a release

There is no prebuilt download. Bytemeter is ad hoc signed, not notarised, so a
downloaded app would carry a quarantine mark and Gatekeeper would refuse it.
Both install routes, Homebrew and a clone, build it on the Mac it runs on,
where there is no such mark. A release is a tag, its notes, and the formula
pointed at it.

1. Bump the version as above and commit it.
2. Run the checks above, date the CHANGELOG heading and commit that, then
   tag that last commit and push both:

   ```bash
   git tag -a vX.Y.Z -m "Bytemeter X.Y.Z"
   git push origin main vX.Y.Z
   ```

3. Create the release, with no files attached:

   ```bash
   gh release create vX.Y.Z --verify-tag --title "Bytemeter X.Y.Z" --notes-file notes.md
   ```

   Write the notes as prose: what changed and why, not a list of commits.

4. Point the formula at the new tag, below.

Never move or re-push a tag once it is published. The formula pins the
checksum of the tag's source tarball, so a moved tag breaks every install until
the formula is updated.

## After a release

1. The release page shows the notes, and the tag points at the commit CI
   passed.
2. The formula on `main` names the new tag and its checksum.
3. Install it as a stranger would, below, and check the version.

## Homebrew

The formula lives in this repository, at `Formula/bytemeter.rb`. There is no
separate tap repository: Homebrew is pointed at this one once, by its address.

```bash
brew tap adi-debug-source/bytemeter https://github.com/Adi-debug-source/bytemeter
brew install adi-debug-source/bytemeter/bytemeter
bytemeter-setup
```

How it works:

1. `brew tap` with an address clones this repository as a tap and finds the
   formula in `Formula/`. The short form, without the address, only works for
   a repository named `homebrew-something`, which is why the address is given.
2. `brew install` downloads the tag's source tarball named in the formula and
   runs `./install.sh --bundle-only #{prefix} --disable-sandbox`. Homebrew
   builds inside a sandbox, and SwiftPM's own sandbox cannot start inside
   another one, hence the flag.
3. The formula keeps `install.sh` and `Scripts/` in `libexec` and writes a
   `bytemeter-setup` wrapper.
4. `bytemeter-setup` runs `install.sh --app #{opt_prefix}/Bytemeter.app`,
   which copies that app to `~/Applications` and loads the login item without
   building anything. Homebrew cannot write to the home folder itself, which
   is why this is a second step. `bytemeter-setup --uninstall` and
   `--dry-run` pass straight through to `install.sh`.

After each release:

1. Take the checksum of the new tag's tarball, as GitHub serves it:

   ```bash
   curl -sL https://github.com/Adi-debug-source/bytemeter/archive/refs/tags/vX.Y.Z.tar.gz | shasum -a 256
   ```

2. In `Formula/bytemeter.rb`, set `url` to the new tag and `sha256` to that
   checksum. Commit it to `main` and push. This commit comes after the tag, so
   the tagged tarball always carries the previous checksum; that is expected,
   because Homebrew reads the formula from `main`, never from the tarball.
3. Check it as a user would:

   ```bash
   brew update
   brew upgrade bytemeter
   brew test bytemeter
   bytemeter-setup
   plutil -extract CFBundleShortVersionString raw -o - ~/Applications/Bytemeter.app/Contents/Info.plist
   ```

   The last line should print the new version, and Bytemeter should be back
   in the menu bar.
4. `brew audit --strict adi-debug-source/bytemeter/bytemeter` should be clean.

## Screenshots and clips

The README's pictures and clips are made from a synthetic month, never from a real database, so they show nobody's usage or app list. They are reproducible: the generator is deterministic for a given `--now`, and the dashboard renders as at `--as-of`. On one version of macOS the stills come out byte for byte the same; another can draw the letters' edges a little differently, so replace only the pictures whose content changed.

| File in `docs/screenshots/` | Made by |
|---|---|
| `dashboard-today.png`, `dashboard-thirty-days.png`, `dashboard-heatmap.png`, `dashboard-apps.png` | the commands below |
| `menu-totals.png` | `Scripts/menu_shots.swift`, step 4 |
| `dashboard-day.gif`, `dashboard-tour.gif` | `Scripts/make_clips.sh`, step 6 |
| `hero.png`, and `docs/github/social-preview.png` | `Scripts/make_art.sh`, step 7 |

```bash
swift build -c release
python3 Scripts/make_demo_db.py /tmp/bytemeter-demo --now 2026-09-29T21:30 --force
.build/release/Bytemeter --dashboard /tmp/bytemeter-demo --as-of 2026-09-29T21:30
swift Scripts/snapshot.swift /tmp/bytemeter-demo/dashboard.html /tmp/bytemeter-demo/page.png
sips -c 2069 2360 --cropOffset 32 220   /tmp/bytemeter-demo/page.png --out docs/screenshots/dashboard-today.png
sips -c 920 2360  --cropOffset 2103 220 /tmp/bytemeter-demo/page.png --out docs/screenshots/dashboard-thirty-days.png
sips -c 896 2336  --cropOffset 3025 232 /tmp/bytemeter-demo/page.png --out docs/screenshots/dashboard-heatmap.png
sips -c 1781 2360 --cropOffset 3921 220 /tmp/bytemeter-demo/page.png --out docs/screenshots/dashboard-apps.png
swift Scripts/snapshot.swift --strip docs/screenshots/dashboard-*.png
sips -s format png -Z 256 --matchTo '/System/Library/ColorSync/Profiles/sRGB Profile.icc' Resources/AppIcon.icns --out docs/icon.png
swift Scripts/snapshot.swift --strip docs/icon.png
```

1. `Scripts/snapshot.swift` renders the page in WebKit, the engine Safari uses, 1400 CSS pixels wide and twice that in pixels. It needs no browser and fetches nothing. It takes the screen's scale, so it needs a Retina screen, and it stops with an error rather than write a blurry image.
2. It prints where each part of the page sits in `page.png`, in pixels, and the crops follow those boxes. The first runs the width of the page body, from 32 pixels down to the bottom of Today by hour less the 2 pixel rule under it. Last 30 days runs from its top to its bottom less its rule. The heatmap takes its panel's own, wider box. The apps picture runs from the top of Top talkers to the bottom of its row. If the dashboard's layout changes, run it and take the numbers again.
3. `sips` swaps the PNG's sRGB mark for gAMA, cHRM and EXIF chunks while it crops. `--strip` takes them out and puts the sRGB mark back, and leaves the pixels alone.
4. The menu image comes from the real menu running read-only against the same database, after the `--dashboard` line above has brought that database up to date. `Scripts/menu_shots.swift` starts `Bytemeter --demo` with `--open-menu`, which opens the menu without a click, has `screencapture` take the menu's window, trims it to the menu's edge, so there is no shadow, and ends the demo. The demo never writes and leaves a running Bytemeter alone. Take it in dark mode, and allow the terminal to record the screen when macOS asks. A screen capture is tagged with the display's own colour profile, Display P3 on a recent Mac, so convert it to sRGB and strip it, as the icon is:

   ```bash
   swift Scripts/menu_shots.swift /tmp/bytemeter-demo 2026-09-29T21:30 docs/screenshots/menu-totals.png
   sips --matchTo '/System/Library/ColorSync/Profiles/sRGB Profile.icc' docs/screenshots/menu-totals.png --out docs/screenshots/menu-totals.png
   swift Scripts/snapshot.swift --strip docs/screenshots/menu-totals.png
   ```

   The menu bar item itself cannot be taken this way: macOS draws it in a window of its own, not the app's.

5. The icon's 256 pixel copy is converted to sRGB the same way, which changes nothing now that `AppIcon.icns` is sRGB itself, and `--strip` then leaves each image with nothing but its pixels and an sRGB mark.
6. The clips need `ffmpeg` (`brew install ffmpeg`) and no screen capture. `Scripts/make_clips.sh` makes a demo database of its own that runs to the end of the same day, builds the dashboard as at every half hour of it, 48 pages in all, and joins the top of each into `dashboard-day.gif` at eight pages a second. `dashboard-tour.gif` shows the page as it stood at 21:30 in six stops, top to foot, each held for 1.8 seconds; the stops are pixel rows in the script, so take them again if the layout changes. Each clip is about half a megabyte.

   ```bash
   Scripts/make_clips.sh
   ```

7. The hero and the social preview are pages of their own, `docs/art/hero.html` and `docs/art/social-preview.html`, sharing `docs/art/art.css`. `Scripts/make_art.sh` copies them into a scratch folder with the two fonts, the icon and the menu and dashboard stills, and renders them with `snapshot.swift --width`. Run it last, after the stills. The figures on the social preview are typed into its page, from the same synthetic month; change them there if the stills change.

   ```bash
   Scripts/make_art.sh
   ```

   The social preview is 1280 by 640 pixels, with 80 pixels clear on every side. GitHub does not read it from the repository: upload `docs/github/social-preview.png` under Settings, General, Social preview.

## Known limits

- **macOS 13.5 and later**, because building needs Swift 5.9 (the Command Line
  Tools 15 or later).
- **Not notarised.** Ad hoc signed only, so there is no prebuilt download.
  Homebrew and a clone both build on the Mac they run on, which avoids
  Gatekeeper's quarantine check.
- **A clock set ahead and then corrected.** While the clock reads earlier than
  the last reading, new readings are filed at the last reading's minute until
  real time catches up. Every byte is still counted once, but the figures look
  still for that stretch. A clock set backwards is handled fully. Using elapsed
  time within a boot session would remove this, and is left for a later
  version, since macOS sets the clock itself and this needs a clock moved by
  hand.
- **An interface unplugged and plugged back in with nobody watching.** The
  kernel starts an interface's counter from zero each time it is attached.
  While Bytemeter runs it reads every 5 seconds, so a replug costs at most one
  reading. With the app quit, or the Mac asleep, there is no reading in
  between, and Bytemeter misses what the interface carried between its last
  reading and the unplug, and then either everything since the replug, if
  the new count in either direction is below the old one, or as much as the
  old count, if neither is. Remembering
  that an interface was seen absent would let the next reading count all of
  the new figure, and is left for a later version, because a wrong absence
  would then count a whole boot's traffic twice.
- **The 32 bit fallback.** It is used only if the 64 bit interface counter
  cannot be read, and it can only recognise a wrap if under 200 MB moved
  between two readings.
