# YUKTI

**Smart mobile-app QA automation.** Point it at your React Native / Expo iOS app and
it builds a **signed simulator app**, runs your **test cases**, and (optionally) lets
any AI agent drive it — all on your Mac's iOS Simulator. No BrowserStack, no cloud
device farm, no physical devices.

> *Yukti* (युक्ति) is Sanskrit for "smart thinking / ingenuity." YUKTI runs the
> **Talos** test-case engine (named for the bronze automaton of Greek myth — an
> automated guardian).

```bash
yukti up qa                     # build + sign + boot + install + launch, one shot
yukti flow flows/example-login.json  # run a deterministic test case
```

---

## Why

The iOS Simulator on your Mac is free and instant. The hard parts are (a) getting a
*signed, installable* simulator build out of a real RN/Expo app and (b) *driving* it
programmatically. YUKTI does both and bakes in the non-obvious fixes that otherwise
cost a team a day each:

| Gotcha | What YUKTI does |
| --- | --- |
| RN/Metro breaks on bleeding-edge Node | pins **node@22** |
| Vendor SDKs (ML Kit, some BLE SDKs) ship **device-only** static libs with no arm64-simulator slice → linker fails on Apple Silicon | `yukti scan` finds them; `excludeIosAutolink` drops them for the sim build |
| An **unsigned** sim build strips entitlements → Firebase/keychain fails (`SecItemCopyMatching -34018`) → **login silently 401s** with valid creds | builds **ad-hoc signed** (`CODE_SIGN_IDENTITY="-"`) so keychain/entitlements work — **no Apple cert or provisioning profile needed for a simulator** |
| Apple-Silicon sims need **arm64**; an x86_64 build won't install | forces `ARCHS=arm64` |
| `idb` bulk text-entry silently **drops characters** | types **char-by-char** |
| `EXPO_PUBLIC_*` inlined at bundle time; some SDKs throw on empty keys | per-variant `.env`; documented placeholders |

That signing row is the killer: the app *looks* built, but every authenticated request
401s and you blame the backend. It's the missing keychain entitlement on an unsigned build.

## AI is optional — two ways to test

1. **Deterministic flows** (the Talos engine) — `yukti flow <file.json>`. Zero AI, runs
   anywhere, CI-ready. This is your regression suite.
2. **AI-driven exploration** — any computer-use agent (**Claude Code**, **OpenAI**, or your
   own) drives the primitives. YUKTI is model-agnostic: it just exposes *see* and *act*.

```bash
yukti shot            # screenshot → the agent reads the PNG
yukti ui              # accessibility tree (labels + point coords)
yukti find "Sign In"  # → "201 705"
yukti tap 201 705 ; yukti type "hello"
```

## Install

```bash
sudo xcode-select -s /Applications/Xcode.app/Contents/Developer   # full Xcode
xcodebuild -downloadPlatform iOS                                  # iOS runtime
brew install node@22 cocoapods watchman
brew trust facebook/fb && brew install idb-companion
/usr/bin/python3 -m pip install --user fb-idb
git clone https://github.com/karlmehta/yukti && cd yukti && chmod +x yukti
./yukti doctor        # verifies everything and tells you what's missing
```

## Quick start

```bash
cd your-rn-app
yukti init            # writes yukti.config.json — set schemes/bundleIds/env per variant
yukti scan            # (optional) find device-only libs to exclude
yukti up qa           # build + boot + install + launch
export TEST_EMAIL=... TEST_PASSWORD=...
yukti flow flows/example-login.json
```

See [`examples/example.config.json`](examples/example.config.json) for a full real config
and [`flows/`](flows/) for template flows (login, form entry) to customize for your app.

### Results

Every flow leaves a JUnit XML file in `yukti-results/` (set `YUKTI_RESULTS_DIR` to
move it) with one entry per step: what ran, how long it took, and - when the run
stops - which step failed and why. It is written even when a flow dies mid-way,
because that is when it matters. The steps after the failed one are in it too, as
`skipped` with `not run: step N failed`. Report viewers and CI read the format as is:

```
- uses: actions/upload-artifact@v4
  with: { name: results, path: yukti-results/ }
```

Typed text is never written to the file, only its length: flow files take
`${TEST_PASSWORD}` from the environment, and an artifact that carries it is worse
than no artifact.

A red step is a `<failure>` when the app did not do what the step expected, and an
`<error>` when the device or the engine could not do its part - the screen
could not be read, the screenshot was not taken (RUNBOOK, "Failure or error").

A flow that fails also leaves what was on the screen, next to its JUnit file:
`<flow>-fail.png` and the last screen tree a step read, `<flow>-fail.xml` on
Android, `<flow>-fail.json` on iOS. The failure names both. The tree is masked:
password fields and everything the flow typed, escaped, in pieces or with
characters lost on the way. The screenshot is not - see RUNBOOK.
When the app of the run (`$YUKTI_VARIANT`) was gone at the failed step, the
failure says so first and has the type `AppGone`, and the device's crash log
is kept beside the screenshot, masked by what the flow typed and nothing else
(RUNBOOK, "What a failed flow leaves").

## Commands

```
yukti doctor            check/guide the toolchain
yukti init              write a starter yukti.config.json
yukti scan              list device-only frameworks (no arm64-sim slice) to exclude
yukti build <variant>   build a signed arm64 simulator .app (local)
yukti pull  <variant>   pull an OFFICIAL simulator build from EAS (needs EXPO_TOKEN)
yukti boot              create/boot the simulator
yukti up    <variant>   build + boot + install + launch
yukti flow  <file>      run a deterministic flow (Talos engine) → yukti-results/<flow>.xml
yukti flow --check <file>  build the flow and stop — no device, nothing performed
yukti shot | ui | find "<label>" | tap <x> <y> | type "<text>" | clear <x> <y>
yukti swipe <x> <y> <toX> <toY>   x and y: pixels (200) or a share of the screen ("50%")
yukti helper stop       Android: stop the resident screen helper (below)
```

### Reading the screen on Android

Every step reads the screen at least once. `uiautomator dump` takes about 2.4 s
a read and refuses a screen that is still moving, so on Android a flow reads
through a resident helper instead: [appium-uiautomator2-server](https://github.com/appium/appium-uiautomator2-server),
two APKs from its GitHub release, pinned by version and sha256, downloaded once
into `${XDG_CACHE_HOME:-~/.cache}/yukti/` (with no `HOME` set, into a private
`yukti-<uid>` directory in `$TMPDIR`) and installed with `adb install -r -g`.
A read then takes a fraction of a second - tens of milliseconds on a still
screen - and the helper waits at most half a second for the screen to settle.
Nothing else of Appium is used. Taps, typing and the `scroll` step still go
through adb; the helper also plays the swipes of a search (`scrollToText`,
`tapText`), with a finger that stops before it lifts, so a search can swipe a
screen at a time without the list running past what it has not read; a list
that runs past all the same is noticed and swiped back to where it was read.
When the helper cannot answer, the run falls back to `uiautomator dump` and
says so once. Each read prints its source and time,
and a flow ends with a count: `screen reads: 41 by the helper, 0 by uiautomator dump, 0 fallback(s)`.
On iOS the count is `screen reads: 41 by idb, 1 idb connect(s), 0 refused`: the
simulator is connected once, and again only after a read that came back empty.

- **Lifetime.** The helper is started by `yukti flow` and stopped when that
  flow ends. Single commands (`yukti ui`, `yukti tap-id` ...) use a helper that
  is already up, and forward to it again if the forward was lost, and otherwise
  dump. A suite runner should set `YUKTI_HELPER_KEEP=1` so
  the helper stays up from one flow to the next, and run `yukti helper stop`
  when the suite ends - including when it fails. The Android template in
  `examples/ci/` does this.
- **One helper per device.** While the helper is up, any other
  `uiautomator dump` on that device - yours, Maestro's, another Appium - is
  killed. Stop it first with `yukti helper stop`.
- **`YUKTI_HELPER=0`** turns it off: nothing is downloaded or installed, every
  read is a dump. For a device that already runs its own Appium, and for
  comparing before and after.
- **On a phone.** The helper listens on port 6790 on every interface of the
  device for as long as it is up: on Wi-Fi that is the screen and its taps open
  to the network. `-g` grants it every runtime permission it declares, and while
  it runs it suppresses other accessibility services, TalkBack included. All of
  that ends when it stops, which is why it does not outlive the run by default.
- **Trust.** The project publishes no checksums; the pinned sha256 are those of
  our own download of the release. They catch a file that changed after the
  pin, not a bad first one.
- **A device where it cannot start** (Android older than 8, a phone that asks
  before every install over USB, another build of the same package signed with
  another key) is tried twice and then left alone for a day; `yukti helper stop`
  clears that.

## CI

Two templates for your app repo, one per platform: copy them into
`.github/workflows/` there and they run the whole thing on every PR.

- [`examples/ci/yukti-qa.yml`](examples/ci/yukti-qa.yml) - iOS on GitHub **macOS
  runners**: build → boot a simulator → run flows → upload results, screenshots
  and a video.
- [`examples/ci/yukti-qa-android.yml`](examples/ci/yukti-qa-android.yml) -
  Android on a **Linux runner**: build the APK with Gradle (or take one built
  elsewhere) → boot an emulator → run flows → upload results and screenshots.

Both leave an artifact `yukti-qa-<platform>-<variant>` with the same layout:
`results/` (one JUnit XML per flow, and on a failed flow its screenshot and its
tree) and `shots/`, so a final job can merge them into one table. QA team
guide: [`docs/RUNBOOK.md`](docs/RUNBOOK.md).

## Optional: official EAS builds

Core is Expo-free. If you use EAS, `yukti pull <variant>` fetches a real simulator
build (add a `simulator` profile with `ios.simulator: true` to `eas.json`, set
`EXPO_TOKEN`). It's a plugin — never a dependency.

## License

MIT — see [LICENSE](LICENSE). Built by Karl Mehta.
