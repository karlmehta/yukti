# YUKTI — QA team runbook

How to run mobile QA on the local iOS Simulator with YUKTI, on every build
(dev / qa / prod). No BrowserStack, no physical devices.

## One-time setup (per Mac, ~30 min mostly download)

```bash
# 1. Full Xcode (not just Command Line Tools)
sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
xcodebuild -downloadPlatform iOS            # iOS simulator runtime (~8 GB)

# 2. Toolchain
brew install node@22 cocoapods watchman
brew trust facebook/fb && brew install idb-companion
/usr/bin/python3 -m pip install --user fb-idb

# 3. YUKTI
git clone https://github.com/karlmehta/yukti ~/yukti && chmod +x ~/yukti/yukti
~/yukti/yukti doctor                        # verifies everything above
```

On iOS the engine runs `idb connect` once per simulator, not before every
screen read: a file `yukti-idb-<udid>` beside `yukti-udid` in `$TMPDIR` says the
connect was made, so later reads and later flows under the same `$TMPDIR` go
without one. A read that comes back empty forgets the file and connects again,
once per read. Each connect prints `· idb connect N ms`, a refused one adds
`refused (exit N)` and idb's last line, and a flow ends with
`screen reads: N by idb, M idb connect(s), K refused`.

Where the rest of a flow's time goes (#213), on both platforms: every action
prints `· tap|swipe|key <tool> N ms`, typing prints one `· text <tool> N ms,
K command(s)` line a step (never the characters), and each fixed pause of the
engine `· pause <reason> N ms`. A command run with its errors hidden (the iOS
describe-point, the Done tap, the drag above the keyboard) prints no line, but
its time is counted. The flow ends with `time by kind: ...` - except a flow
that fails on `scrollToText` or `scrollToId`, which loses its end lines (#218) -
and its JUnit file carries `time-read`, `time-action`, `time-point` (the describe-point
before an iOS tap), `time-lookup` (the parse of a tree for an element),
`time-pause` and `time-other` (what is left), in ms; together they are the
flow's time.

A simulator can get stuck answering a blank tree - the app's root alone, with no
size and nothing in it - on every read of one app process, while the app runs
and its screen is drawn (#191). Reading again does not help; a new process of
the app does. So, inside a running flow and only before the flow acts on the
screen, the engine reads once more after a second and, if the tree is still
blank, relaunches the app once (`relaunch`, data kept) and reads again. It says
`relaunching it once`, and the flow ends with `relaunched for a blank tree: N`.
Once the flow has acted (a step other than a wait, a check, a screenshot, a
fixture or a permission has started), nothing is relaunched: the flow would go
on from the app's first screen. That step fails as a screen that cannot be
judged, with the reason said once, and the next flow is relaunched by its own
first read. Outside a flow (`yukti assert-id` and the other commands) nothing is
relaunched. A flow that starts with a check of what the previous flow left on
the screen would, after a relaunch, check the app's first screen instead: start
every flow from a known state (see "Starting a flow from a known state"). This
is a workaround; why idb gets stuck is open.

What a blank tree is, as far as it was measured: idb answers fast and with
status 0, the root is the app's own process, and the app did not answer the
accessibility request - idb fills a request left unanswered with an empty one.
A step that fails on it says so: `the app did not answer the accessibility
request in time`. In the one full CI run measured, the app's interface had
stopped as well (a screen stayed in its loading state 45 s after its data came
in); an app still drawing right after a launch gives the same tree, so the
message does not say it.

To find what holds the app, the engine samples the app's threads before
anything ends its process: before the relaunch above, again after it if the new
process is blank as well, and, when the flow had acted, with the failure (the
next flow relaunches). Once per app process a flow sees blank, so one stuck
process is taken at most twice - with the failure of the flow it stuck in and
before the next flow's relaunch: two points in time, and the cost of each. They
go to `<flow>-threads-<pid>.txt` beside the failure's screenshot and tree, taken
by `sample`, or, when it is missing, refused or gave no stacks, by `sample`
inside the simulator, then by lldb; a way counts only when its file holds
stacks. Each is capped at `$YUKTI_THREADS_S` seconds (20; symbolizing on a slow
runner may need more), and its process group is killed at the cap. On a failure
the screenshot comes after the threads, and the result says how long they took.
lldb prints the values of arguments where the app has debug information;
`sample` prints names only. Next to them, `<flow>-idb-stalls-<pid>.txt` holds
the last 200 `ax_stall_probe` lines of idb-companion's log (fb-idb appends the
companion's stderr to `/tmp/idb/logs/<udid>`; `$YUKTI_IDB_LOGS` names another
directory) - those lines only, numbers about the app's main thread and the
host. What could not be taken is one line in the result, and the flow fails or
passes as it would have; a flow that passed keeps the files and the lines in
its result too.

## Run against a build

```bash
cd ~/workspace/your-rn-app                 # the app repo
export YUKTI_CONFIG=~/yukti/examples/example.config.json
export TEST_EMAIL='...'  TEST_PASSWORD='...'   # a QA test account (never your own)

~/yukti/yukti up dev                        # build (signed) + boot sim + install + launch
for f in ~/yukti/flows/*.json; do ~/yukti/yukti flow "$f"; done
```

Screenshots land in `$TMPDIR` (the flows name them). Review, or feed them to an
AI agent for exploratory follow-up.

### An APK that is already built (Android)

`up` builds first, so `install` takes the APK the build step just produced. When
the artifact came from somewhere else - an earlier CI job, a download, a colleague -
name it and skip the build:

```bash
~/yukti/yukti boot
~/yukti/yukti install android-qa --apk ~/Downloads/app-qa-release.apk
~/yukti/yukti launch android-qa
```

A variant that always installs the same artifact can say so in the config
instead, as `variants.<v>.apkPath`. Three sources, in this order: `--apk`, then
`apkPath`, then the APK `yukti build` produced. A path that is not a file stops
the run and says which of the three named it, rather than handing an empty path
to `adb`.

`apkPath` is a path, not a shell word: `~` in it is a directory called `~`, so
write the path out or keep it relative to the config. A relative `apkPath` is
relative to the config file that names it, not to the
directory the command was typed in - the same config installs the same file from
a laptop and from a CI job. A relative `--apk` is what you typed, so it is
relative to where you typed it.

`--apk` belongs to `install` alone. `up` builds and then installs what it built;
naming an artifact means skipping the build, which is `boot`, `install --apk`
and `launch` - and `up --apk` stops at once as an unknown variant rather than
starting a build nobody wanted.

`--apk` is Android only: on iOS `install` takes the `.app` that `yukti build` or
`yukti pull` left, and the flag stops the run rather than being ignored.

## Which variant

| Variant | Backend | Firebase project | Test account |
| --- | --- | --- | --- |
| `dev` / `qa` | api-qa.example.com | your-qa-firebase-project | a **QA-tenant** account (e.g. qa-test@example.com) |
| `prod` | api.example.com | your-prod-firebase-project | a dedicated **prod test** account (not a real member) |

A QA account only exists in its own Firebase project — a prod account will 400 on
a QA build and vice-versa. Use the matching account per variant.

## Which platform

One run drives one platform, resolved before the command starts and printed as
`platform: android (from variant 'android-qa')`. Three sources, in this order:

1. `$YUKTI_PLATFORM`, which beats everything - this is how CI pins a run.
2. The platform of the variant this command is about: the one you named
   (`yukti up android-qa`), else `$YUKTI_VARIANT`.
3. The top-level `"platform"` in the config.

A variant that names its own platform states a fact about that variant, so
`$YUKTI_PLATFORM` saying one thing and the variant in hand another is not a
preference to resolve: the run stops and prints both. Pin the environment for a
suite, name the variant for a one-off, and the two never need to argue.

When none of the three answers, the run stops and says so. It does not pick one:
a run that guesses the platform drives the wrong tooling and reports ordinary
failures several steps away from the cause. `yukti init` writes the top-level
field, so a config it made always answers; a hand-written config that keeps the
platform only inside its variants needs either a variant on the command line,
`$YUKTI_VARIANT`, or that field added.

The QA panel answers the same question the same way, and hands its answer to
every CLI call it makes rather than letting the child reach one of its own. It
prints the answer and where it came from at startup
(`platform: android (from variant 'android-qa')`) and serves both at
`/api/health`, and the variant dropdown shows the platform each variant will
actually run - a variant that names none shows the top-level one. The
contradiction above stops the panel as it stops the CLI: it reports the same
sentence at startup, at `/api/health` and in the panel's log, and claims no
platform while it stands.

That answer also decides what a tap recorded in the panel is written against. On
Android the screenshot is in physical pixels and `adb shell input tap` takes the
same pixels, so the basis is the screenshot itself; on iOS the PNG is a 2x/3x
raster and carries no point size, so the device's point size stands (an iPhone 16
Pro is 402x874, and `YUKTI_DEVICE_PT_W` / `YUKTI_DEVICE_PT_H` set it for another
device - set by hand, they win on both platforms). Recording Android taps
against a fixed iPhone pair is the reason this is written down: the coordinates
land somewhere else on the screen, the tap misses, nothing fails, and the run
breaks several steps later on an assert about something unrelated.

## Add a test case

Flows are JSON in `flows/`. Steps: `wait`, `waitFor`, `waitForId` (one id, or a list: the first to come),
`waitForNotText`, `waitForNotId`, `screenshot`,
`tap {x,y}`, `tapText`, `optionalTapText`, `tapId`, `type`, `clearText {x,y}`,
`clearTextId`, `pressKey`, `hideKeyboard`, `scroll`, `swipe {x,y,toX,toY}`, `scrollToText`, `scrollToId`,
`dismiss`, `assertText`, `assertId`, `assertBox`, `assertBoxId`, `assertCount`,
`assertCountId`, `assertNumber`, `swipeId`, `swipeText`, `launch`,
`stopApp`, `clearState`, `background`, `foreground`, `relaunch`, `openNotifications`, `closeNotifications`, `fixture`, `include`. Recorded coordinates are
**points**
(iPhone 16 Pro = 402×874), scaled to the screen the run is on; a coordinate may
also be a share of the screen (`"50%"`), see "A place on the screen, and a swipe". Prefer `tapText` (finds by accessibility label) over
raw coords so flows survive layout changes. `${VARS}` in `value` expand from env,
and a variable that is not set stops the flow before its first step, naming it -
the value used to be typed in as written, sixteen literal characters of
`${TEST_PASSWORD}`, under a log line that said `type 16 chars`. A `$` followed by
a name is read as a variable wherever it appears in a value, and there is no way
to write a literal one: a caption like `$USD`, or a password with a `$` in the
middle of it, has to come from the environment too.

### The top level of a flow file

The engine reads `"steps"`, and `"prepare"` and `"teardown"` of the flow file
itself (a block carries only `"steps"`); `"name"` and `"note"` are what Studio
writes, and the engine leaves them be. A key a letter or two off `"prepare"` or
`"teardown"`, or one off `"steps"` - case not counted - is a typo, and `flow
--check` and the run refuse it: `"prepar" is not a key the engine reads - did you
mean "prepare"?`. It used to be skipped, and the flow ran without its
preparation (#248).

Any other key is the suite's own - the features a flow checks, when to skip it -
and the engine does not read it. A suite can list those keys at the top level of
the config:

```json
{ "flowKeys": ["tags", "owner", "skip_on"] }
```

With the list, a key that is neither the engine's nor listed is a warning with
the file and the key (`! flow.json: "feat" is not a key the engine reads, nor one
"flowKeys" in yukti.config.json lists - skipped`), and the flow runs. A suite's
own key that looks like an engine key - `"prepared"`, `"step"` - is listed in
`"flowKeys"`, and is then not refused. Without the list nothing is said about the
other keys. `"flowKeys"` is read from the top level of the config only, not from
a variant. A config that is there and cannot be read is refused by `--check` too.

### Assertions, and matching by id

`assertText` is the checkpoint of a flow, so it matches only what a person can
perceive: the visible text or the accessibility label of an element that is on
screen right now - real size, centre inside the window. It never matches a
resource-id, a class name or any other markup, and it does **not** scroll: put
`scrollToText` in front of it when the target sits below the fold. That step
fails the flow if the label never comes into view, so the assertion after it
runs on the screen it was written for.

The match is the **whole label, case as written**. Leading and trailing spaces
do not count, and a two-line caption reads as one line. A partial match is
available, and has to be asked for:

```json
{"do":"assertText","value":"Network & internet"},
{"do":"assertText","value":"internet","match":"contains"}
```

`"match":"contains"` folds case as well, which is what makes it weak: `net`
then passes on a screen that only says `Network & internet`. Use it where a
label carries a value that changes, and prefer the default everywhere else.

A text check looks at the whole screen, so a second element with the same
words answers for the one the check is about: a greeting that lost the name
still passes when a card below it opens with the name. `"in"` names the
element by id, and only that element and the nodes that lie within its bounds
count (#102):

```json
{"do":"waitFor","value":", ${FIRST_NAME}!","match":"contains","in":"greeting-text"}
```

The element is the one `tapId` would tap: the first with that id, of real size,
on the screen - the last segment of `resource-id` on Android, or the full
`resource-id` when the value names the package (`com.app:id/greeting-text`), the
accessibility identifier on iOS. When it is not there the step says `no element with id` in
the words of `tapId`, with `(named by "in")` in the words so the miss is not read as the
target's, and with the frame when the element is in the tree at zero size or outside the
screen; when it is there without the text, `not in the element
with id`. `assertText`, `assertNotText`, `waitFor`, `assertCount`,
`assertCountId` and `assertNumber` take the key; `waitFor`
keeps polling while the element is missing and while it is there without the
text. `assertNotText` with `"in"` fails
when the element is missing, since nothing can be absent from what is not on
the screen; without `"in"` it is the stronger claim, absent anywhere. The iOS
half is written from the code and not measured, and one difference is known:
uiautomator clips a child's bounds to its parent, idb reports a frame as it is,
so on iOS a label wider than its container may read as "not in the element".

`"in"` names the first element with its id, so in a list whose rows repeat the
same ids it reads the first row only. Two keys say which row (#180):

```json
{"do":"assertText","value":"20 kg","in":"history-row-amount","inIndex":1},
{"do":"waitFor","value":"${SAVED}","in":"history-row-amount","inAny":true}
```

`"inIndex": N` is the N-th element with the id, counted from 0 as `"index"`
counts: top to bottom, then left to right, only what is on the screen and of
real size - the element `tapId` with that index would tap, as long as no two
elements with the id lie one inside the other: of such a pair `tapId` takes the
one inside, `"inIndex"` the one around (below). An index past the
last element stops the step and says how many there were: `index 3 is out of
range: 3 elements with id 'history-row-amount' (named by "in") on the screen`;
`waitFor` keeps polling until the row is there, and `assertNotText` fails: nothing
is absent from a row that is not on the screen. `"inAny": true` looks inside
every element with the id at once: the text checks and `tapText` find the match
in any of them, and when several rows hold it they take the first in the order
of the screen, as index 0 would: the first of the matches that rank best, so for
`tapText` a button comes before a caption that only contains the words, as with
`"index"` (#46) - `tapText` taps the top row, not the first row in the tree. `assertNotText` with `"inAny"` passes when the text is in none of
the rows. `assertCount` and `assertCountId` with `"inAny"` count inside each
element on its own and pass when the count holds in at least one row - "a row
with exactly two options", not two options in all the rows together; the line
gives every count. That is "at least one row" for every op: with rows of 3 and 1
options, `{"do":"assertCountId","value":"opt","in":"row","inAny":true,"op":"atMost","count":2}`
passes on the row of 1, and `"op":"exact","count":0` passes when one row has
none. "No row has more than two" is not a count with `"inAny"`: check the rows
one by one with `"inIndex"`.

`"in"` names a container, so when two elements with the id lie one inside the
other - a wrapper and a view in it with the same `testID` - both keys keep the
one around: `"inIndex"` counts it once, `"inAny"` looks in all of it, and
`"inIndex": 0` is the element plain `"in"` takes when that one is the top one.
On Android a node one pixel past the edge of its row is still inside it (#226),
on iOS a frame has to lie within the row exactly (#199), for these keys as for
plain `"in"`.

Both keys go on the steps that take `"in"`, and need it. They do not go
together, and `"index"` does not go with `"inAny"`: it would not say whether it
counts inside one row or across all of them - name the row with `"inIndex"`.
`"inAny": false` is the same as no key. Without either key `"in"` works as
before. The iOS half is written from the code and run against the fake `idb`
only.

A link that is only a part of a longer text - "Terms of Use" in "By
continuing you agree to the Terms of Use and the Privacy Policy." - is tapped
with `tapText` and `"in"` (#146):

```json
{"do":"tapText","value":"Terms of Use","in":"consent-note"}
```

The tap lands on the link's own element inside the one named by id, never on
the centre of the note, which may or may not be the link. The link needs an
element of its own, and the app gives it one: in React Native a nested
`<Text onPress>` is one with its parent until it carries
`accessibilityRole="link"` (measured on Android 15: without the role the dump
holds one TextView and no node for the link). With the role, by the React
Native source and not measured yet, Android lists the link as a virtual node
with its own bounds and the link's words as `content-desc`, and iOS as an
element with its own frame. Without it the step fails with `has no element of its own to
tap` instead of tapping the centre. With `"in"` the value is the link's whole
words: an element counts when its whole text or label is the value, and one
that only contains it is a longer text - the note, or a text inside the view
that carries the id. Two links with the same words in one element go to the
first in the tree, as equal matches always do; two different links are two
steps with their own words. The step reads the screen once and does not
scroll, like `tapId`, so it does not take `"timeout"`.

The locator verbs - `tapText`, `optionalTapText`, `scrollToText` - are not
assertions, and their matching is unchanged: they still match a substring and
fold case, and they rank the candidates - except `tapText` with `"in"`, above,
which takes only the whole words. What `scrollToText` does on a miss is
new, and it is below. Naming a button is not a statement about its
capitalisation; asserting one is.

An id that only contains the query ranks below the element whose id is the
query, unless its label has the words too or it is a text field (#243): a card named by its id is the
card, not the clickable first row whose id begins with the card's. A label that
is the query still beats a container whose id is the query - the Home tab, not
a screen with the id `home`.

When two candidates rank the same and one lies inside the other, the innermost one
wins. A dialog can carry the label of its own button on the whole window, and
the window used to take the tap: the middle of the screen was pressed, the
button was not, and the step passed. Equal candidates that are not nested - the
same button in every row of a list - go to the first one, as before.

The other direction is `assertNotText` and `assertNotId`: the checkpoint for
what must be gone - the error message after a valid retry, the paywall a
subscriber must not see, the row that was deleted. They match exactly as their
positive halves do, `"match":"contains"` included, and they fail when the element
IS found.

They are about the screen as it is now and they never scroll. A count of swipes cannot
prove that something is absent, and they change the state the next step is about
to check; "not anywhere in this list" is a `scroll` of your own followed by the
assertion. The case they are built around is the other one: a screen that could
not be read has no element on it either, and a negative assertion that took that
for an answer would pass on every broken dump. Both of them fail instead - an
unreadable screen, and a screen whose own bounds are missing so that nothing on
it can be called visible, are failures of the step, never absence.

When the thing has to go rather than be gone already - a save sheet closing, a
spinner, an old value being replaced - `waitForNotText` and `waitForNotId` poll
instead of looking once, the way `waitFor` does for an arrival:

```json
{"do":"tapText","value":"Save"},
{"do":"waitForNotId","value":"save-sheet","timeout":15}
```

They pass as soon as a read finds the element gone, and fail when it is still
there at the timeout (`"timeout"` in seconds, default 10), with where it was.
The same rule holds: a read of a screen that could not be read is not counted as
gone. The wait goes on, and a timeout whose last read failed is a failure that
says the screen cannot be read - so a wait on a sheet does not go green on an
app that crashed under it. `waitForNotText` matches as `assertNotText` does,
`"match":"contains"` included; neither takes `"in"` yet.

Gone is checked, not going: a wait for a spinner that has not come up yet
passes on its first read, and so does a wait whose text is misspelt, since an
exact match that finds nothing is absence. When the spinner can be late, wait
for it to arrive first (`waitForId` with `"optional": true`), then for it to go.

`match` belongs to the assertion, so `assertText`, `assertNotText` and the waits
that follow the same rules - `waitFor`, below, and `waitForNotText` - are the
only steps that take it. Any other step given a `match` fails instead of
ignoring it: a step that reads as exact while the verb folds case is a suite
that is weaker than it looks.

"On screen" means inside the window and of non-zero size. It does not model
overlap: a label underneath a modal or an alert is still reported as on screen,
on both platforms, because the dialog and the label live in the same tree.

```json
{"do":"scrollToText","value":"Weight History"},
{"do":"assertText","value":"Weight History"}
```

`tapId` and `assertId` take an accessibility identifier (iOS) or the last segment
of an Android `resource-id` - `com.app:id/email` matches `email` - or the full
`resource-id` when the value names the package (`com.app:id/email`, the precise
choice when a system dialog and the app share a segment), and require an
exact match: no text fallback, no ranking. An empty value always fails, so a
misspelled key stops the run instead of tapping a random point. Neither verb
scrolls, and when several elements share one id the first usable one in the tree
wins - an element with no size is skipped.

```json
{"do":"tapId","value":"submit"},
{"do":"assertId","value":"weight_card"}
```

On Android a notification banner can cover the element: the banner is a window of
the system, not in the app's tree, and a tap on it opens the notification. Before
`tapId`, `tapText` and `optionalTapText` the engine asks the device where the
notification shade takes touches (`dumpsys input`). A banner over the point is
swiped away first, with up to three swipes, and the step says so. Then the
element is looked up again, and tapped only when it is still at that point. When
the banner stays, or the element moved, nothing is tapped: `tapId` and `tapText`
fail and say which, `optionalTapText` says it and the flow goes on. After such a
swipe Android shows no banner of the same app for a minute, by default. A target
in the shade itself is tapped as it is. This works on Android 11 and later; on
older ones the tap goes as before.

`tapId` taps the centre of the element unless the step says where: `"at"` names
a point inside it as whole shares of its width and height, from its left and top
edge. A slider with stops often has one id on the whole track, and its middle
stop is reachable only as a point on the track - a share, not pixels, so the same
flow sets the same stop on any screen size. Either share left out stays at the
centre, `100%` is the last pixel inside, and a point off the screen fails the
step. On iOS the point is checked like the centre is: a thumb with an id of its
own over it fails the step as covered, so tap the thumb by its id or the track
away from it. On Android a point under a bar pinned over the element's list, or
outside that list (#264), fails as covered too (both below).

```json
{"do":"tapId","value":"slider-track","at":{"x":"50%"}}
```

`assertBox` and `assertBoxId` check the geometry of the element a locator
finds - the numbers the lookup reads to decide whether it is on the screen and
then drops. A touch target that shrank below the tappable minimum, a header
that slid under the notch, a banner that went edge to edge: all three are one
step, and the failure carries the measured size and the corners, not the word
"failed".

```json
{"do":"assertBoxId","value":"primary-cta","box":{"minWidth":"48dp","minHeight":"48dp"}},
{"do":"assertBoxId","value":"screen-header","box":{"minY":"5%"}},
{"do":"assertBox","value":"Reconnect","box":{"minX":16,"maxX":"95%"}}
```

The constraints are `minWidth`, `minHeight`, `maxWidth`, `maxHeight` for the
size and `minX`, `minY`, `maxX`, `maxY` for the edges - `minX` and `minY` are
the left and top edge, `maxX` and `maxY` the right and bottom one. A value is a
number of pixels (`48`), a number of dp (`"48dp"`), or a whole share of the
screen (`"5%"`) - of the width for the horizontal four, of the height for the
vertical four.

Write a design rule in dp, not in pixels: a touch target is 48dp on Android and
44pt on iOS, and on a 320 dpi screen 48 pixels is 24dp - half the minimum,
asserted as if it held. Android converts with the density the device reports;
an iOS frame is already in points, so a dp is a point there. A step without a
constraint is refused when the flow is built.

A constraint can also be another element. `above`, `below`, `leftOf` and
`rightOf` take its id and compare the two boxes; `apart` says the two do not
overlap. Where the other element sits depends on the device and the content, so
"the pill is above the tab bar" written as a share of the screen holds on one
phone and not on the next; measured against the bar, it holds on both.

```json
{"do":"assertBoxId","value":"chat-pill","box":{"above":"tab-bar"}},
{"do":"assertBoxId","value":"card-b","box":{"below":"card-a","apart":"card-a"}}
```

`below` means the top edge of this element is at or under the bottom edge of the
other one, whatever their horizontal place; the other three read the same way.
Edges that touch keep the relation, an overlap breaks it. The other element is
always found by id, for `assertBox` too, and both boxes come from one read of the
screen. The failure prints both: `expected below 'card-a' (1080x100 at
[0,500][1080,600])`. A step that compares an element with itself is refused when
the flow is built.
Several elements on the screen under one id - the same button in every row -
are measured by the first of them in the tree, on either side of the
comparison, unless the step names one with `"index"` (below); the index picks
the element measured, never the one it is compared with, so a relation between
rows still needs ids that tell the rows apart.

### One of several matches: `index`, and how many: `assertCount`

A form of three fields with no captions of their own, a grid of equal cards, a
list where every row repeats the same options under the same ids: the lookup
finds them all and acts on one, so no wording of `tapText` or `tapId` reaches
the second. `"index"` names which one, counting from 0 (#46):

```json
{"do":"tapId","value":"card-input","index":1},
{"do":"tapText","value":"Continue","index":2}
```

The count runs in the order of the screen, not of the tree: rows top to bottom,
then left to right by the centre of the frame. Two elements are one row when
their vertical centres differ by less than half the height of the smaller one,
measured from the first element of the row. Dump order was the other candidate
and is not used, because the two platforms disagree on it: uiautomator returns
a tree, idb a flat list in traversal order. What is counted is what the step
would have chosen from: the matches that rank equally best, on the screen, of
real size, and inside the `"in"` element when the step has one. For `tapText`
the rank is the one it always had - an exact label over a partial one, a field
or a button over a plain caption, an exact id over an id that only contains the
query (#243) - so a caption next to a button is not counted
next to it; the miss says how many matched less closely and were left out. A
match that holds another match within it is the frame around that control and
is not counted, and two matches with the same box count once: a React Native
row labelled on itself and on the text inside it is one row, on Android as on
iOS, where the two arrive merged.

An index past the last match stops the step and says how many there were, 0
included -
`index 3 is out of range: 3 elements match 'Continue' as closely as the best
match on the screen` - rather than tapping the first one. `waitFor` and `waitForId` keep polling until that
match appears and say the same on timeout; `optionalTapText` skips. `tapText`
with an index does not scroll: a swipe changes what the index counts, so put
`scrollToText` in front of it when the rows are below the fold. The verbs that
take it are `tapText`, `optionalTapText`, `tapId`, `clearTextId`, `assertText`,
`assertId`, `assertBox`, `assertBoxId`, `waitFor` and `waitForId`. Without the
key every step looks up exactly as before. The index is a key of a flow step
only: `yukti tap-text`, `tap-id`, `assert`, `assert-id`, `clear-id` and
`wait-for` take the arguments they took before it.

With `"in"` the index counts inside that element only. `"in"` names the first
element with its id; "option 2 of the lowest row" is `"inIndex"` for the row
and `"index"` for the option (#180), or the index alone counted down the whole
screen - two rows of two options make it index 3.

`assertCount` and `assertCountId` count the same list and compare it with a
number (#47):

```json
{"do":"assertCount","value":"Item","op":"atLeast","count":2},
{"do":"assertCountId","value":"result-row","op":"exact","count":5}
```

`"op"` is `atLeast`, `exact` or `atMost`. `atLeast` is the guard that a list
filled - `assertText` passes on a list of one, which is the case such a check is
written to catch - and `atLeast` 0 is refused, since it passes on any screen.
`assertCount` matches the text as `assertText` does, `"match":"contains"`
included; `assertCountId` takes the id exactly. Elements off the screen and of
zero size are not counted, on either platform. The number found is in the line
whichever way it ends: `2 elements match 'Item' on the screen, expected at
least 3`, and the failure carries it into the JUnit file. With `"in"` the count
is taken inside that element - the options of one row, by id:
`{"do":"assertCountId","value":"opt","in":"row","op":"exact","count":2}`. As
with the index, `"in"` names the first element with its id; `"inIndex"` names
another, and `"inAny"` counts in each row and passes when one holds (#180). Neither verb scrolls,
and neither waits for the count to change (#92).

On iOS a container marked `accessible` merges its children into one element, so
three cards can arrive as one; that difference is #88, and until it is settled
a count on iOS is the count of what the accessibility tree reports. The iOS
half of both keys is written from the code and run against the fake `idb` only.

### A number on the screen: `assertNumber`

`assertText` compares strings, so it can say that a label reads `212%` and
cannot say that whatever it reads is below 200. `assertNumber` (#50) finds the
words in `"value"`, reads the number next to them and compares it, in one of
three shapes:

```json
{"do":"assertNumber","value":"Progress","op":"lessThan","number":200},
{"do":"assertNumber","value":"Steps","equals":8000,"tolerance":"2%"},
{"do":"assertNumber","value":"Steps","equals":8000,"tolerance":5},
{"do":"assertNumber","value":"Weight","between":[30,300]}
```

`"op"` is `lessThan`, `greaterThan` or `equals`, with `"number"`. `"equals"`
takes an optional `"tolerance"`: a number is how far the value read may be
either way, a share written `"2%"` is that share of the expected number, and
the edge is included; `"op":"equals"` takes it too. The ends of `"between"` are
included. A number in the flow is a JSON number or text that holds one, so a
variable can fill it, with at most 15 digits either side of the point.

The element is found as `assertText` with `"match":"contains"` finds it - the
words anywhere in the text or description on Android, the `AXLabel`, `AXValue`
or title on iOS - and the number is read in the field the words were found in.
An element whose field has a number beside the words wins over an earlier one
without: a heading `Steps` does not stand in for the row `Steps 2,848` under it.
The words are taken where they first stand in the field, in any case. The
number read is the one nearest them - the last before them or the first after
them, whichever is closer, the one after on a tie - and never one inside the
words; spaces, a colon or an equals sign right after the words count as part
of them. On `Rate 72, Steps 2,848` the step for `Steps` reads 2848, not 72; on
`Min: 60 Max: 180` the step for `Max` reads 180; and `"value":"Day 3"` on
`Day 3: 2,848 steps` reads 2848. Words that end in a colon or an equals sign
are a label - in the field or in the value, `"Rate"` and `"Rate:"` alike - and
its number is read only after it, up to the next colon or equals sign:
`Rate: -- Steps: 2,848` has no number for `Rate`, rather than the 2848 of
`Steps`. A label written without a colon is not told from text, so
`Rate -- Steps 2,848` reads 2848 for `Rate`. Other separators - a dash, a point, an arrow - are not part of
the words, and a number before them may be nearer. One routine reads it on both
platforms:

- a no-break space, a narrow no-break space, a thin space or an apostrophe
  between groups of three digits groups thousands: `2 848` written with a
  no-break space, `1'234`; an ordinary space does not, so `3 100 kg` is 3;
- with a comma and a point in one number, the last of them is the decimal mark:
  `1,234.5`, `1.234,5`; one of them between every group of three digits groups
  thousands: `1,234,567`; commas between groups of two that end in three are the
  Indian grouping: `12,34,567`;
- a lone comma after one to three digits that do not start with 0, and before
  exactly three digits, groups thousands (`1,234`), anywhere else it is the
  decimal comma (`12,5`, `0,125`, `1000,500`); a lone point is always the
  decimal point (`1.4 mi`) - so `1.234` on a screen that writes thousands with
  a point reads 1.234, and the line says so; a point with nothing before it
  but the start, a space or a sign that is not a letter, a digit or another
  point starts a fraction (`.5` is 0.5, but `No.5` and `in...5` are 5);
- what follows the number is not part of it: `60 km/h` is 60, `212%` is 212,
  `12/20` is 12; a minus right before the number is its sign, unless a letter
  or a digit stands before the minus (`-3` is minus three, `A-7` is 7); a dash,
  a minus with a space after it and brackets do not make a number negative;
- only the digits 0-9 are read.

The number read is in the line whichever way the step ends: `Steps: read 7900,
expected 8000 ±2% - the element reads 'Steps 7,900'`, and a failure carries it
into the JUnit file. A field with no number beside the words fails by name,
`'Steps' is on the screen with no number beside it`, not as a number out of
range.

The number has to be in the same field as the words. Two layouts are not read
and fail that way: the words in one field of an element and the number in
another - `AXLabel` `Steps` and `AXValue` `2,848` on iOS, the usual shape of a
gauge or a progress bar, or the text and the description on Android - and the
words and the number as two elements side by side. The first names the other
field in the failure (`its value reads '2,848'`); the second needs the number
found by its own id, which this step does not do yet.

The step takes `"index"` and `"in"` as `assertText` does, and refuses
`"timeout"`, `"x"` and `"y"`: it reads the screen once, as it is. It does not
scroll, does not wait for the number to change, and does not carry a number from one
step to another - comparing a figure on one screen with one on the next is a
language of its own and not part of the step. The iOS half is written from the
code and run against the fake `idb` only.

Discover labels/coords for a screen:
```bash
~/yukti/yukti ui | python3 -m json.tool | less      # accessibility tree
~/yukti/yukti find "Sign In"                         # -> "201 705"
```

### When a step fails

A step that ends with a non-zero status now fails the flow, and the message
names it: `step 7 'tapText' failed (exit 1)`. Until now only an explicit failure
inside a verb could stop a run - `adb` refusing a tap, a launch of a package
that is not installed, a `clearText` on a dead device all reported PASS, and the
JUnit file said `failures="0"`.

Twenty-four more ways a flow stops, the first four of them typos that used to pass:

- a step name the runner does not know;
- a `"match"` value that is neither `exact` nor `contains`;
- a `"match"` key on a step that does not take one;
- an `"in"` key on a step other than `assertText`, `assertNotText`, `waitFor`,
  `tapText`, `assertCount`, `assertCountId` and `assertNumber`, or one that is empty;
- an `"inIndex"` or `"inAny"` without `"in"`, `"inIndex"` with `"inAny": true`, an `"inIndex"`
  that is not a whole number from 0, an `"inAny"` that is not true or false, and
  `"index"` with `"inAny": true`;
- a `tapText` with both `"in"` and `"timeout"` - with `"in"` it does not scroll;
- an `"index"` on a step that does not look one element up, or one that is not a
  whole number from 0; and an index past the last match, which names how many
  matched;
- an `"op"` or a `"count"` on a step other than `assertCount` and
  `assertCountId`, one of the two missing there, an op other than `atLeast`,
  `exact` or `atMost`, a count that is not a whole number from 0, or `atLeast` 0;
- an `assertNumber` with no comparison or with two, an `"op"` other than
  `lessThan`, `greaterThan` or `equals` or one without `"number"`, a
  `"between"` that is not two numbers lowest first, a number with more than 15
  digits either side of the point, a `"tolerance"` that is neither a number nor
  a share like `"2%"`, is below 0 or goes with anything but `equals`, a
  `"timeout"`, `"x"` or `"y"` on it, and `"number"`, `"equals"`,
  `"tolerance"` or `"between"` on any other step;
- a `wait` whose value is not a number - `sleep` refuses it;
- a `"value"` on a `hideKeyboard`, which has nothing to read one with;
- a `pressKey` naming a key the tool does not have;
- a `pressKey` asking for `back` on iOS, which has no Back key;
- a `scroll`, or a `scrollToText`, given a direction that is not `up`, `down`,
  `left` or `right` - the unknown ones used to swipe down and say nothing;
- a `swipeId` or a `swipeText` with no `"direction"`, or with one that is not
  one of those four;
- an `"edges"` value other than `clear`, and a `"direction"` or an `"edges"` on
  a step that does not take one;
- a `scrollToText` with `"edges":"clear"` whose element comes into view and never
  lands clear of the edges - a row under a sticky bar, most often;
- a `clearText` whose coordinates land on something that is not a text field;
- a `clearText` whose coordinates land on a disabled field, or on one that
  cannot take focus, or a tap that leaves focus in a different field than the
  one named;
- a condition that cannot be answered: a screen that could not be read, or one
  whose own bounds are missing so that nothing on it can be called visible;
- a `"when"` that is not an object of conditions, is empty, names a condition the
  tool does not know, carries a value that is not text, or names a platform that
  is neither `ios` nor `android` - all of them before the first step runs;
- a `"title"` that is not text, is empty, or contains a character the runner
  separates fields with; an `include` takes no title;
- a key the tool does not know on a step or on an `include`, `wehn` for `when`
  first among them: a key nobody reads is a line of the file that does not do
  what it says, and a mistyped condition means a step that runs every time;
- a `clearText` that ran and left text in the field, or ran on Android 11 or
  older, where the key combination it uses does not exist. There is no quiet
  fallback to deleting character by character: on such a device the step says so
  and stops. The version check is what stops it, and it fires before the first
  key is sent. What it covers for is the line after it: on Android 11 the shell
  answers an unknown command with its usage text and a zero exit code, so a
  refusal from the key combination itself would go unnoticed there - and the
  read-back at the end is the guard if this threshold is ever wrong again.

### Forms with more than one field (Android)

While the keyboard is up it covers the controls under it, so a flow that fills a
second field, or taps Save, has to close it first: `hideKeyboard` between the
fields. It asks the input method itself whether a keyboard is up and, only
while one is, presses Back: the input method takes Back while it is shown. The
exceptions are a field that handles Back before the input method does (Android's
`onKeyPreIme`, used by some chat and emoji inputs) and the moment right after a
tap, when the state can say "shown" before the keyboard is drawn - there Back
can reach the screen. Then the step waits up to 2 s for the keyboard to go.
Escape comes second, and only for a keyboard Back left up, with a warning:
escape is not taken by the input method, it reaches the window, and a dialog
around the field - a React Native `Modal` among them - takes it as Back and
closes, field and all. So the step reads the focused window before and after
escape, and a window that changed fails the step ("escape closed the keyboard
and the window with it"); a device that names no focused window leaves that
unchecked and says so. If a keyboard is still up after both, the step fails
rather than letting the next tap land on a key.

A keyboard on its way (#244). A tap that opens a new screen or question can put
focus in a text field there (`autoFocus`), and the input method draws the
keyboard a moment later. So when the input method says "down", the step reads
the tree: with a text field holding focus it asks the input method again every
0.5 s for up to 2 s, and a keyboard that comes up gets 0.5 s more to be drawn
before Back. With no focused field the answer stands at once. Each such step
reads the tree once, and a tree that cannot be read stops it. Focus is read
once: right after a tap that opens a new screen, the new field may not be
mounted yet and holds no focus, and the step says "no keyboard was up" with the
keyboard still to come. Wait for the new field first:

```json
{ "do": "tapId", "value": "next" },
{ "do": "waitForId", "value": "answer-2" },
{ "do": "hideKeyboard" }
```

`scroll` and the other searches ask once before a swipe, as before.

Two consequences worth knowing before writing flows:

- the field loses focus when the keyboard closes (measured on API 35), so tap the
  field again before typing into it - `type` goes to whatever holds focus, and
  with none it goes nowhere. A `scroll`, a `scrollToText` or a `tapText` that has
  to search closes the keyboard by itself before its first swipe, so the same
  holds after one of those;
- `pressKey` is the general form and `hideKeyboard` is built on it. Use
  `pressKey enter` to submit a form from the keyboard, and `hideKeyboard` when
  what you need is the keyboard gone. `pressKey back` is not a way to close a
  keyboard: a flow cannot tell whether the keyboard is still up when it
  presses it, and with the keyboard down Back leaves the screen, or the app,
  which is what it did to this rig at the second press. A flow that pressed
  Back right after typing, to close a keyboard over a field inside a dialog,
  uses `hideKeyboard` instead: it presses Back only while the input method
  says the keyboard is up.

`clearText` empties a field with select-all and one delete, then reads the field
back and fails if anything is left. It never prints what the field held - a
password reaches the log as a count and nothing else. The field it clears is the
one the tap focused: when the keyboard opens and the layout moves, the field is
no longer under the coordinates that reached it, and the step says so in a
warning rather than reading a different node. A field the keyboard moved keeps
its left and right edges, its height and its id; a focused field that does not
is another field, and the step fails. `clearTextId` also takes the focused field
as its own when the id is non-empty and no other node on the screen carries it,
before the tap and after it - wherever the field moved and whatever width it has
(a form that scrolled when focus left the field above, a clear button that goes
away with the text). An id that several fields share (list rows) settles
nothing, and `clearText` by coordinates keeps to the shape. On Android the step reads the screen twice:
once before the tap, once after the delete. A third read comes in two cases -
the field shows text after the delete, which may be its hint, and one more
delete tells the two apart; or another field held focus before the tap, and the
field is checked before any key so that the other one is never cleared. When no
field held focus before the tap, focus that went somewhere else - a field the app
focused on its own, a dialog the field opened - is caught after the keys, not
before them: the step fails, and that other field has been cleared.

`clearTextId` empties the field with that id: the same select-all, the same
read-back, the field named the way the rest of the flow names things. It taps
the field itself, so a `type` written after it goes where the clear went. The
read that finds the id is the read the clear starts from: two reads in all.

`pressKey tab` moves focus without a tap, which reaches a field the keyboard is
covering - the keyboard stays up through it. It is not a way to walk from field
to field, though: it follows the whole focus order. On a two-field form measured
here the second field was three presses away, behind a button and a dropdown,
and that count belongs to that layout and no other. Tap the field, or close the
keyboard and tap it.

Not everything that looks like a field is one. A composer or a search bar can be
a plain view that carries the placeholder as its accessibility label and becomes
a real text field only once it is tapped - `clearText` refuses it until then,
and correctly: there is nothing to clear yet. Tap it first, then clear.

One contract to know before pointing it at a field that is not a plain text box:
it deletes, and a delete on an empty input means whatever the app decides. In a
chip field it removes the last chip, in a split OTP input it moves into the
previous cell. That is true of the delete the verb sends and of the one it sends
to tell an empty field from a hint.

On iOS an empty field reports its placeholder as its value, and idb names no
placeholder, so what is left after the deletes is told apart by one digit: it
replaces a placeholder and is added to text, and it is deleted again before the
field is judged. A field that acts on every key, such as a search, sees the
digit come and go. A field that formats what is typed (a phone mask) or takes no
digits cannot be told apart, and the step fails.

`hideKeyboard` on iOS closes the keyboard with a short drag just above the keys,
which works on a screen whose scroll view dismisses the keyboard on a drag. A
swipe step that finds the keyboard up closes it the same way. The keyboard is
found by its keys: the lower-case "delete" key and the one-character keys in
its cluster, so an app's own "+" higher up does not move the top of the
keyboard. A keyboard the drag leaves up - or one that reaches so high there is
no room for the drag - gets the "Done" button of the bar on top of the keys,
checked the same way after it. That button is tapped only when it is the bar's
for certain: its bottom edge within 80 points above the keys and not below
their top (a return key labelled Done is Return), at most 50 points high and a
quarter of the keys wide, right-aligned with them, and inside the toolbar on
top of the keys when the tree lists one. That Done is the app's own button -
iOS adds no bar to a text keyboard - and while many only close the keyboard,
some commit a value or submit, so the run says "the app's own button, it may
have acted": the drag is the safe close, Done the fallback with a side effect.
This fallback is written from the idb tree format and not yet measured on a
simulator. A Done in the navigation bar, or a
full-width Done riding on the keyboard, is the form's own button and is not
tapped. The label is matched in English: a simulator in another language
skips this step. Neither step ever presses Return, because Return can submit
the form or put a newline into a multi-line field, and there is no tap
"outside the field": no point can be aimed so that it is sure to miss every
element that acts. A keyboard still up fails the step, which lists what it
tried and what it did not ("... - not tried: Done (no Done button above the
keyboard) - ..."). A flow whose form may take Return closes the keyboard with
`pressKey enter` instead.

The flow file itself is now read in full before the first step runs, and a file
the runner cannot turn into steps stops the run there: JSON it cannot parse, no
`steps` list, a `null` where a value belongs, a variable that is not set, or a
value carrying the character the runner separates its fields with. A block the
flow includes is read at the same moment and answers the same way, naming itself
rather than the flow that pulled it in. None of those
produced a failure before - the steps were generated straight into the loop,
where the generator's status was lost, so a file that yielded no steps at all
still ended with `flow complete`.

A value is one value, whatever is inside it. A caption that wraps onto two lines
can be written with the line break in it, and the lookup folds whitespace on both
sides of the comparison. The step used to end at that line break: the first half
ran as the step, the second half arrived as a step of its own, and the failure
quoted a string the flow file did not contain.

`dismiss` and `optionalTapText` keep their exception, and it is narrow: a label
that is not on screen is the state those two exist to tolerate. A device that
refuses the tap is not that state, and it fails the flow like any other step.
The third exception is a `waitForId` with `"optional": true` (see `waitFor`
below): it tolerates a timeout and nothing else.

`dismiss` reads the screen once per round rather than once per label. It knows
nine interstitial labels, and it used to ask the device for the screen for each
of them in turn - nine reads of a screen that nothing had touched, about twenty
seconds on an Android emulator, whether or not anything was there to dismiss.
Now the nine are looked for in one tree, the first one found is tapped, and the
next round reads the screen again, because the tap changed it. A clean screen
costs one read; two interstitials stacked cost three. After the sixth tap the
step stops and says so, without reading the screen a seventh time - it does not
claim to know what is left on it. A screen that answers every tap with another
interstitial is news, not something to keep tapping at.

A label is the whole text or description of an element, in any case (#230). A
card's subtitle that held the word "later" in a long sentence was taken for a
"Later" button, and its centre was tapped six times. Now "later" inside a longer
text is no button; a button "Later" or "LATER" is. An id is no label either: the
element must say the label, not be named after it. A text field that holds the
label is no button. A closing "!", "." or "..." and spaces are no part of the
label, on both sides: a button "Got it!" is the label "Got it". This is the
whole-label rule `assertText` uses by default, with the case folded and the
closing mark left out (`assertText` keeps the mark and the case).

A label does not say whose button it is (#227). A card had a footer button
"Skip" of its own; `dismiss` took it for a pop-up, the card moved on to its next
question, the keyboard came up, and the taps after the first went into the
keyboard. An id does not say it either: the app's own pop-ups carry ids too. So
the app names them. `"dismissIds"` at the top level of the config lists the ids
of the app's buttons `dismiss` may tap:

```json
{ "dismissIds": ["tour-skip-button", "reminder-not-now"] }
```

With the key there, a label whose touch target is the app's element with an id
not on the list is left alone, with a warning that names the id, and the other
matches of the same label are asked in turn - a tour's "Skip" over a card with
a "Skip" of its own is tapped, the card's is not. A target without an id, or
another app's - a system dialog, the password manager's sheet - is tapped as
before, and so is a native dialog the app opens: its buttons carry the
framework's ids (`android:id/button2`), not the app's, and on iOS no identifier. The touch target is what a tap at the point reaches: on
Android the smallest clickable node there (the button around its text), on iOS
the smallest control. On Android "the app's" is the package of
`$YUKTI_VARIANT`, so a run with the key names its variant, or the step stops and
says so. Without the key `dismiss` taps by the label, whole, as above.

An element whose id is on the list is found by that id, whatever its label
says (a change in #230: before, a listed id was tapped only when a word of the
label had found the element first; now every listed id on the screen is tapped,
unless something covers it, so the list names buttons to tap): a button "Skip tour" that carries a listed id is dismissed, though the
label "Skip" is not all of its text. The nine labels are looked for first, as
whole labels; the listed ids after them.

While a keyboard is up, `dismiss` taps nothing and says so, with or without the
key. The keyboard draws in a window of its own, outside the tree the labels are
looked for in, so a label under it is still found and the tap lands on a key - a
person cannot reach under it either. Android reports whether the keyboard is up
and not where it is, so this holds for the whole screen on both platforms. The
step that follows meets the screen as it is: a keyboard that does not go away
is a finding, not something for `dismiss` to work around.

`scrollToText` takes the direction to look in - `"direction"`: `up`, `down`
(the default), `left`, `right` - and `"edges":"clear"` to land the element away
from the band edges instead of merely inside the band, and `"timeout"` - how
long to wait at the end of the list for it to grow (seconds, default 5; see
below). A plain `scroll` takes the
same four directions as its `"value"`.

`scrollToId` (#181) is the same search, with the same keys, misses and wait at
the end of the list; it finds the element by its id, the way `tapId` does,
instead of by its label. Use it for a target below the fold that has a testID:
the step then does not depend on the copy, which a renamed label, another
locale or the same words elsewhere on the screen would break. Like
`scrollToText` it takes no `"index"` and no `"in"`.

One difference on iOS. idb lists elements outside the window too, and the
search by label keeps them: a label above the screen is found there, and
`scrollToText` swipes towards it whatever its `"direction"`. The search by id
keeps only what is on the screen, as every search does on Android: a target
above the screen needs `"direction":"up"`. Written and checked against the fake
idb and the fake adb only; not yet run on a device or a simulator.

A bar pinned over the list (#225), Android. A form with a pinned button at its
foot draws a footer over the last rows of the list, and those rows are still in
the tree and on the screen. The engine takes a bar from the tree: a node drawn
after the list (later in the tree, outside the list and its containers) whose top
is inside the visible part of the list, whose bottom reaches the foot of that
part, and which holds something to touch or read - inside it in the tree, or
drawn after it inside its frame. The second is how the app draws a form's footer:
an empty box from the footer's top to the foot of the screen, and the button as
the box's next sibling, ending short of the foot; the bar is the box, from its
top. A node inside a list that also holds the list (a card of the page over the
foot of a strip that scrolls sideways inside the page) is no bar over it: it
scrolls with the page. Then, in the column of the element, the band of
`scrollToText` / `scrollToId` ends at the top of the bar, and the search swipes
until the element stands above it (the log says `a bar is pinned over the list
from y N`). With `"edges":"clear"` the margin is still measured from the band's
edge, not from the bar: the element's centre stands above the bar and a fifth of
the band in from the band's ends, so a row in full view above a raised tab is
clear; a tall element can still reach under the bar. When the
list ends (or the swipes run out) with the element still under the bar, the step
fails: `under a bar pinned over its list, and the swipes did not bring it above
the bar`. A bar of any width counts in its own column: the raised middle button
of a tab bar laid out below the list, which sticks up into its last rows, is one.
A bar at least half as wide as the list also ends the part of the list a swipe
starts in. With no element on the screen to go by, the search swipes the list a
person sees most of (its part inside the band, down to a bar) and never a list
another list is drawn over: with a bottom sheet open that has a list of its own,
that is the sheet's list, whatever the height of the sheet, not the strip of
the page above it. A tap on a point inside a bar (`tapId`, `tapText`,
`optionalTapText`, `swipeId`, `swipeText`, and dismiss) fails as
`covered by <id>`, as on iOS (`optionalTapText` and dismiss leave it alone and
go on), and `assertId` on an element under one fails - when the bar also
covers half the element's width: a row as wide as the list under a narrow
raised tab is still seen. Not seen as a
bar: a footer laid out below the list that does not reach into it, an empty
shape with nothing drawn in its frame (a fade), a button floating over the list
with nothing behind it that reaches the list's foot, and a bar raised over the
list from before it in the tree (z-index). A wide transparent layer at the foot
of the screen that lets touches through, with a button drawn in it, is read as a
bar. A bottom sheet with no list of its own leaves the page's list the only
one: a search for a row not on the screen swipes the part of the page above the
sheet (on a device that is the sheet's backdrop, and what the touch does to the
sheet is not measured). When that part is shorter than 150 px, too short for a
swipe of 60 px, or the sheet starts above the list, the swipe is drawn on the
whole list, as before #225, and lands on the sheet. Nothing in such a sheet
scrolls: close the sheet before a search of the page. A
sheet that starts above the page's list (as tall as the screen) is no bar over
it, so a row of the page under it reads as on the screen. iOS is unchanged: its
tree is flat and does not say what is drawn over what; there the hit test of
the tap stops the tap. Checked against the fake adb and against saved trees of
the app (1080x2400); not yet run on a device.

An element outside its list (#264), Android. A row scrolled out of a list stays
in the tree with a frame outside the list, from the far edge of the row to the
edge it left by. When the list starts lower than
the band (a bottom sheet with a head of its own) or ends higher, the centre of
such a frame is in the band, and it used to pass as on the screen with 0 swipes:
the tap went to what lies beside the list. Now, for a search up or down, the
centre has to be inside the visible part of every list that holds the element.
Outside it the search swipes that list - not the page under the sheet - the way
that brings the element in, whatever the `"direction"` of the step, and the log
says `the target is at y N, outside its list, which shows y A..B`. When the list
ends (or the swipes run out) with the element still outside, the step fails:
`outside the visible part of its list, and the swipes did not bring it in`. A
tap or a swipe that starts on such an element fails as `covered by the edge of
its list` (`optionalTapText` and dismiss leave it alone and go on). `assertId`
and the waits are unchanged (#266): they still take such an element as on the
screen. A strip that scrolls sideways is not judged across the screen. iOS is
unchanged: whether a row scrolled out of a list answers this way there has not
been measured. Checked against the fake adb, a saved tree and one flow on an
Android 15 emulator, where one swipe brought the row in.

On Android an up or down swipe goes down the middle of the screen, from 70% of
its height to 30% of it (the other way for `up`). It used to be a fixed 400 pixels
near the top, a sixth of a 1080x2400 screen, and eight of those did not reach the
bottom of a long list. On any screen the run can measure, every vertical `scroll`
now goes further than it did before, at the same speed: a flow that counted on a
short swipe to stop near something should use `scrollToText` with
`"edges":"clear"`. `scrollToText` itself aims inside the list, see below.

On iOS an up or down swipe follows the same proportions in points. It used to be
320 to 720 points, 400 of the 874 on the recording basis. The new one is 349 there,
383 on a 956-point phone and 325 on an 812-point one: shorter on every iPhone, and
longer only on a screen taller than 1000 points. Written, not measured - no Mac.

On Android a sideways swipe goes across the widest element on screen that says it
scrolls and is wider than it is tall: a carousel, a tab strip. When the screen
has none, it goes across the middle and the run says so - and that line is a warning, not
a note: a horizontal swipe over a row that does not claim the gesture can be
taken for a press on it. Measured on the app under test, a `scroll left` across
the Settings list opened the share sheet of the row it crossed, and a search of
eight swipes did it eight times. A direction belongs where something scrolls
that way.

On iOS the sideways swipe goes across the middle of the screen and says nothing:
the tree there does not report which elements scroll. Written, not measured - no
Mac.

On Android a `scroll up` or `scroll down` step returns once the screen holds
still (#233). `input swipe` lifts the finger while it still moves, and the page
runs on past the finger after the swipe: the next swipe landed on a moving page,
and a tap right after it stopped the page instead of pressing. The step now
reads the screen after the swipe until two reads in a row put every element in
the same place. After 2 seconds - looked at between reads, and never before the
second read - a screen still moving (an animation, a carousel) is left with a
warning and the flow goes on. A `wait` after such a `scroll` should no longer be
needed (written, not yet measured on a device).

`scroll left` and `scroll right`, and every `scroll` on iOS, do not wait for the
app to settle. An assertion written straight after one can read a moving
screen: leave a `wait` or a `waitFor` between them.

`"edges":"clear"` keeps swiping until the element sits a fifth of the band in
from both ends, and fails naming its position if it never does. A row under a
sticky bottom bar cannot be moved, and that failure is the point: the tap that
would follow is the thing the request exists to prevent. At the end of the list
the band is no longer the measure (#139): the last row of a list that ends low on
the screen can never reach the clear band, so there the element passes when its
frame is whole inside the visible part of the list - the list cut at the band and
at a bar pinned over it - and nothing is drawn over it, and fails naming the edge
its frame crosses or what lies over it. On Android "drawn over" is read from the
tree: a node drawn after the outermost list that holds the element (after the
element, when no list holds it) that can be touched or read and meets the frame, other
than the parts of the element's own touchable. What the list itself holds is
not over the element, even when the app lays a title out as the next sibling of
its header. Limits on Android: a node of the same list drawn over the element
(a section header that sticks inside the list) is not seen, nor is a bar that
comes before the list in the tree (as for the band, #225). If the tree cannot
be read for it, the step passes with `could not read what is over`. On iOS the
tree is flat, so the element's centre is asked as a tap asks it; a cover off
the centre passes there, as it does for a tap, and no answer passes with the
same line.

Those swipes follow the element's position, not the search direction. A row at
the top edge travels down the screen; nudging it the way the search walked would
push it out of view and report it missing. `"direction"` finds the element, the
step places it.

`scrollToText` and `tapText` do not swipe down the middle of the screen when the
screen has a list. They pick the element that says it scrolls on the axis of the
search. On Android that is `scrollable="true"`, and the class decides the axis:
a HorizontalScrollView scrolls sideways, any other ScrollView or ListView up and
down, and only the rest is judged by shape. On iOS it is a scroll view, table or
collection.

The swipe starts inside that list, on a line of text where there is one, away
from anything inside it that says it scrolls, from a slider and from a chart
drawn with react-native-svg. The element under the first touch is the one that
takes the gesture. Measured on the app under test: on the Progress screen both
the swipe and the control swipe started on a chart, the list did not move, and
the search reported the end of a list it had barely begun. Text does not hold on
to a drag, so a line of text is the first choice, and fixed points in the list
are the fallback. The swipe travels up to 40% of the visible part of the list.

Across the screen the swipe starts at least 52 dp from either side (52 points
on iOS). Within 50 dp of its left edge a stack screen takes a touch as the back
gesture, and the list under it never gets the drag: measured on the app under
test, a swipe down from x 96 px at density 320 moved nothing six times out of
six, and once at x 100; the same swipe from x 104 moved the list (#123). A line of text that
reaches into the strip is used from its part outside it. Without the density
the strip is a seventh of the screen width, and the run says so once.

On Android with the screen helper up, a search swipes a screen at a time while
the element is not on the screen: 80% of the visible list, so a fifth of it is
read twice. The helper plays the gesture with a finger that stops before it
lifts, so the list stops where the finger stopped and no row goes by unread.
The finger slows down first: the last stretch of the way, 2% of the screen
height (half the swipe at most), takes as long as all the way before it, and
only then the finger stays and lifts (#224). Without that slow tail the stop
held about every other time on a phone and on an emulator, and the list ran on
up to 2.5 times the finger; with it the list moved 0.8-0.9 of the finger on
both, swipe after swipe. Each swipe of a search takes 0.3 s longer for it.

Those 300 ms of the tail are where a run starts, and the run tunes them
(#229). What stops the list is the tail's speed, not its length, and the speed
a device takes for a stop is its own: on the phone tails of 60 and 121 dp/s
held 28 swipes of 28, and at 181 dp/s the list ran on 1.4 times the finger. A
read after a swipe of the helper can show the list further than the finger
went, which a finger that stopped does not do: the element travelled more than
the swipe (the share of a distance swipe above 1 - above 1.5 the log also has
`· distance scroll ratio ... out of range`), `· swipe went past the gesture`,
a `target lost` line whose rows moved more than `x1.00` the swipe, or an
element on the screen before the swipe and after it that travelled more than
the finger on the axis of the swipe, the way the finger went. That last one
has no line of its own: it
is what a tail of almost nothing gives - the element is in every read and
jumps over the band each time. The floor in a lost line (`the element left
the list: at least ...`) counts only when it says `no row in both reads`, and
then above `x1.00`: with rows in both reads that moved less than the finger,
or `moved 0`, the line is not counted, whatever its floor - an element can
leave the tree without the list moving it. The tail held when the element -
on the screen in both reads, or below the fold for a distance swipe -
travelled 0.5-1 of the finger, the way the finger went. One swipe is judged
once, by the first of these its read gives. Two signs in a row in one flow,
with no swipe that held between them, and the tail takes half as long again.
The search says so once:
`· swipe tail: the list ran on past the finger twice in a row (x1.42, past the gesture) - the tail now takes 450 ms (step 1 of 3)`.
The slower tail stays as long as the run directory does: the next flows of
the run start with it, and a new run starts at 300 ms. A runner that sets no
`YUKTI_RUN_DIR` gets a new directory for every invocation - a flow, or a
single command - and the tail is tuned inside it. Three steps at most, 450, 675 and 1012 ms: a
swipe is then 0.7 s longer than at the start. One such read alone changes
nothing: content that grew above the element looks the same once, and does
not repeat. A list that snaps by pages (a pager, a carousel with the next
card peeking in) moves a page on every swipe and looks the same as a tail
that did not hold: there the steps and the last line say nothing about the
device, only that the swipes became slower. Swipes on adb and on iOS are never
counted. These lines need
nothing done - they say why the swipes of the run became slower.
`· swipe tail: 1012 ms and the list still runs on - the gesture does not hold on this device`
is the ceiling, said once per flow: the tail stays at 1012 ms, and the search
still gets there by its ways back (#117 and #196, below), slower. Nothing is
to be switched off. Open an issue with the device (screen size, density,
Android version) and these lines: the gesture needs a measurement on that
device.

A busy device can still let a list run on (#117). So each swipe of the helper
names the rows it should leave on the screen, and the next read looks for them.
When none of them is there, the search says
`· swipe went past the gesture - going back`, swipes back by two fifths until
one of them is on the screen again, or the element, or the start of the list,
and goes on from there by two fifths for the rest of the step. That happens once
per step. A list running past again is only said.
Before its first swipe of a screen at a time, the search reads the whole screen,
with the helper's `allowInvisibleElements` on for that one read (#116): rows below the
fold come with their place in the list (`· full tree 412 nodes 196 ms`). Every
other read keeps the setting off. When the element is below the fold, the search
swipes by the distance to it, so that it stops in the middle of the part of the
list the step looks at, and reads the screen as usual. Before each next swipe of
this kind it reads the whole screen again and corrects the length by how far the
element really moved. When the element is nowhere in the full tree but rows
below the fold are, the search swipes by distance to the lowest of them, and then
goes on as before, with the same end of the list. A lazy list keeps no rows below
the fold and is searched as before. The search leaves the distance swipes, and
goes on as before, when a swipe moved nothing; when only
the full tree has it on the screen (`· distance scroll: the full tree has the
element on the screen`); when the full read failed (`· full tree not read
(helper: rc N) M ms`); and when the list ran past the swipe, which is caught the same
way (`... going back (distance)`). An element that moved less than half or more
than one and a half of the swipe is said (`· distance scroll ratio ... out of
range - using 1`), the next swipe is not corrected by it, and the distance
swipes go on.
When the element is gone from the screen and from the full tree after a distance
swipe, the swipe carried it above (`· distance scroll lost the target - going
back`, #122): the search leaves the distance swipes and goes back with the usual
short swipes until the element is on the screen. A way back that reaches the
start of the list without it turns forward again, as the way back after a list
that ran past does.
When an element that was in the read before a swipe is not in the read after
it, the search says so in one line (#196): where the element was, where the
first and the last row of the list stood before and after the swipe, and how far
the list moved, told by the labelled rows the two reads share. Rows that moved
more than 8 px and rows that stayed are counted apart - a header or a tab bar
stays while the content moves - and the move is the middle one of the rows that
moved. A negative move is towards the start of the axis (up the screen, or
left): `· target lost after the swipe - it was at 540 1900; list rows 300..2100
-> 300..2100, moved -800 (5 rows in both reads)`; with rows that stayed, `moved
-350 (1 row), 2 rows did not move`. `moved 0` is a list that did not move at
all while the element left it. `no row in both reads` is a list that moved
further than the screen, a list whose rows changed, or a list with no row on
the screen (`-> none`); a list gone from the tree says `now no list in the
dump`. Rows whose label two of them carry are left out. Rows are told by a hash
of their label, and no label is printed. A list that moved also gets the move
against the finger of the swipe that lost the element (`, x1.45 the 916 px
swipe`), and, when the element itself says more - from where it was to the edge
of the list it left by - a floor: `; the element left the list: at least 2018,
x2.20`. Both are estimates of the device's inertia, not a measurement: the
shared rows can say less than the list moved, and an element can leave the tree
without the list moving it. The trees of the run settle it. After a
blind swipe (no list in the read before it) the rows are the labelled elements
of the whole screen, and the line says whether the screen moved: `· target lost
after a blind swipe - it was at 170 4587, screen 402 x 874; no list in the read
before the swipe; screen rows 320..320 -> 320..320, moved 0 (1 row in both
reads)` (#220).
After a swipe of a list that was to bring the element into the band, the search
then goes back against that swipe (#196): `· going back up, against the swipe
that lost the target (1 of 3); the next approach is 400 px`. Against that swipe and not to the start of the
list - an element at the top edge is brought down by a swipe up and lost below
the screen, so the way back is down. Once an element was seen, every swipe of
the step is a short one: a swipe of a screen could carry it past the band
again. The start of the list without it turns forward again, as on the other
ways back. The way back is as long as the swipe that lost the element, which
returns the list to where the element was seen, and every approach after it is
half as long as the one that lost it, 60 px at least (#196 step 3): on a phone
whose list runs on past the finger (measured on one phone: about two times the
finger, before the helper's gesture had its slow tail, #224) the same pair of swipes would swing the
element past the band and back for good. Three ways back at most: lost a fourth
time, the search stops (`· target lost again after 3 ways back - the search
stops`) and fails with
`came into view ... and the swipes took it out of view again`. After a blind
swipe there is no way back: no list to go back in, and an element far below the
screen was never on its way into the band.
Apart from the way back, searching up, left or right, without the helper and
on iOS is as it was.
Without the helper, and on iOS, a swipe lets go at the speed it moved and the
list runs on a little, so the swipe stays at 40%. Each swipe prints how it went
and what it cost (`· swipe helper 1300 ms 540,1800 -> 540,600`, with where the
helper's finger went down and lifted; `· swipe adb 830 ms`), and each
search its total (`· search 4 swipes 5120 ms`). A search stops after two
minutes of swiping, which on the slowest reader is the thirty swipes it used
to be allowed.
It starts between 15% and 90% of that part, which is already clipped clear of
the status bar and the gesture bar, and keeps at least a twentieth of it before
the end it travels towards.
The keyboard is not part of the list, and a swipe that starts on its keys is
typed, not scrolled: Gboard reads a drag across the keys as glide typing and puts
a word into the focused field. So before its first swipe the step asks whether a
keyboard is up. When one is, the step closes it the way `hideKeyboard` does, says
so in the run, and reads the screen again before it swipes - what it looks for
may have been under the keys. A keyboard that does not close, or a device that
does not say whether one is up, fails the step. A label that is already in view
needs no swipe, and the keyboard is left as it is. `scroll` and the search inside
`tapText` ask the same question.

The search stops at the end of the list. After each swipe it compares the first
and the last row of the list on the screen, by label and position; nothing
outside the list is compared, so the status bar clock is not movement. A swipe
that moved nothing is followed by a control swipe from another point, shorter
and, on Android, slower. When that one moves nothing either, the list stopped
moving - but a screen often lays out its lower part after the first paint, so
that is not yet the end. Without the element on the screen, the search keeps
reading the screen and sending the control swipe, with a second's pause, for the
step's `"timeout"` (seconds, default 5). The element appearing, or a swipe that
moves the list again, ends the wait and the search goes on. Nothing within the
wait is the end. A real end costs the wait once per step; an element already on
the screen at the end, or one the swipes already took out of view, is not
waited for. `tapText` searches the same way and takes the same `"timeout"`;
with `"in"` it does not search at all and takes no timeout (#146).
Two minutes of swiping is the safety net for a list that is still moving. A screen with no
list in its dump keeps the old eight swipes down the middle. On iOS all of this
is written, not measured - no Mac.

A miss reads as one of these. Never seen, the list ended: `reached the end of the
list going down and it did not grow for 5s, '<label>' is not in it` - in that
direction, from where the search started, after the wait for a late lower part. Never seen, still moving: `still moving after 120s of swiping down,
'<label>' not found`. Never seen, no list in the dump: `no scrollable list on
screen - searched 8 swipes down, '<label>' not found`, after a warning that the
swipes go down the middle. Seen and swiped away: `came into view at 540 1879 and
the swipes took it out of view again` - "not on screen" would be a false reason
for an element the run had on the screen, which is the class the assertions
themselves were fixed for. With `"edges":"clear"`, seen but stuck at the end:
`is at the end of the list and cannot be moved clear of the band edge; its frame,
y 2100..2260, reaches below the visible part of the list, which ends at y 2200 -
the edge of the list` - the edge is named, not guessed.

One limit, on x. The clear band is a little over half the width, and a sideways
swipe travels two fifths of the visible list, so on a narrow screen -
or against a list that moves content by the whole swipe - an element at one edge
can fly past the other and be nudged back, until the swipes run out. The step
then fails with the position it could not place, which is the honest answer; if
it happens to you, place the element with a `scroll` of your own and drop the
key.

`scrollToText` fails the flow when the label never arrives: it swipes until the
list ends or the safety net runs out, and a miss is the failure, named with the label.
It used to pass on that miss. An empty value fails with its own message.

`type` on Android reads the field back. The value goes in eight characters at a
time, and after the last piece the focused text field has to hold what was sent -
the text itself, or one dot per character in a password field. A field that does
not is emptied and typed again, up to three times, and then the step fails with
`arrived N of M characters`. The message carries counts, never the value. This is
what an emulator under load needs: `input text` drops characters there and still
reports success. It also means `type` needs a text field with focus - tap one
first. A password field that already holds text is refused before the first key,
because its dots cannot be typed again: clear it before typing. Only ASCII can be
typed on Android; anything else is refused rather than typed in part. The step
reads the screen twice, whatever the length: once before the first key, once
after the last. A read costs seconds on an emulator, a piece of eight does not.

A field that filters what is typed - a digits-only amount drops letters - never
holds the whole value, so the read-back would retype it three times and fail.
`"shows"` on the step names what the field holds once the value is typed:
`{"do":"type","value":"12a!","shows":"12"}`. The value is still sent whole; the
read-back, its retries and its failure check `shows` instead, on Android and on
iOS, and the failure says `the field does not show what "shows" expects`, with
counts and never the text. Without the key nothing changes. An empty `shows` is
refused: a field that shows nothing new cannot be told from a field the keys
never reached. The report masks a text field by the typed value - four of its
characters in a row, or at least half of it and at least four characters in
order - so a short `shows` such as `12` of `12a!` stays readable in the report.
`shows` is for fields that filter what is typed, not for secrets: a password
field is masked whole by its own flag, whatever was typed.

`type` on iOS keeps typing one key at a time - idb's bulk text drops characters -
and now reads back the same way: the text fields before the first key and after
the last. idb does not say which field has focus, so the field that was typed
into is the one whose value changed, and it has to hold what it held plus the
value, or the value alone. A field that does not is cleared of what arrived and
typed again, three times in all, and the step fails with the same counts. A key
idb refuses stops the step instead of being skipped.

`type` on iOS is written from the idb docs and has not been run on a simulator
yet. Until it has, a flow that depends on the value follows it with an
`assertText` or an `assertId`.

### Waiting for a screen

`wait` is a sleep and nothing else. A flow that synchronises with sleeps has two
bad options: sleep too little and go red at random, or sleep too much and pay
that on every run of every flow.

`waitFor` polls for the element and fails when it does not arrive:

```json
{"do":"waitFor","value":"Weight History","timeout":15},
{"do":"waitForId","value":"weight_card"},
{"do":"waitFor","value":"items in cart","match":"contains"}
```

`timeout` is whole seconds and defaults to 10; a timeout that is not a positive
whole number fails the step rather than falling back to the default. The match
rules are the ones `assertText` uses - the whole label, case as written, with
`"match":"contains"` available - so a wait and the assertion after it agree on
what they are looking at. `waitForId` matches the id exactly, and like every
step but those two it refuses a `match` key instead of ignoring it.

`waitFor` does **not** scroll: it waits for what the screen is about to show,
not for what sits below the fold. Keep `scrollToText` for the fold, and note
that it is not a wait - it swipes between its tries, so on a screen that is
still loading it scrolls the content away instead of waiting for it.

A screen that cannot be read is not the same as an element that has not arrived.
The poll keeps going while the screen is unreadable, and the message on timeout
says which of the two happened.

By id, "not on screen" is three states, and a `waitForId` timeout names the one
it ended in, from one more read of the screen:

```
waitFor id FAILED: 'chat-button' not on screen after 20s - not in the tree
waitFor id FAILED: 'chat-button' not on screen after 20s - at zero size [174,60][174,60]
waitFor id FAILED: 'chat-button' not on screen after 20s - outside the screen at [100,2500][250,2550]
```

The front of the message is what it always was, so a reader that looks for
`not on screen after` still finds it. Zero size is the control that grows in
with an animation and sometimes stays at its starting point: it is in the tree,
and nothing can tap it. If that last read finds the element after all, the step
passes. An element with no bounds (Android) or no frame (iOS) has no place at
all and counts as not in the tree. When the id is on a zero-size element and
also on one of real size outside the screen, zero size wins: the timeout says
`at zero size` and `zeroSizeId` holds, though a scroll is what would bring the
other one in.

`"optional": true` on `waitForId` turns the timeout into a skip: a `~` line with
the same words and `- optional, the flow goes on`, a `skipped` testcase whose
message starts with `optional wait ended, the flow went on:` - not the
`condition not met:` of a `when` - and the next step runs. A screen that cannot
be read still stops the flow. Only `waitForId` takes the key, and only `true` or
`false`; anything else is refused before the run, `--check` included. This is
the wait a fixed `wait` plus a condition used to stand in for: it costs nothing
when the element arrives early, and it waits long enough when it arrives late.

`"selected"` and `"checked"` on `assertId` and `waitForId` ask the element found
by the id for its state: `{"do":"assertId","value":"week-tab","selected":true}`.
A tap on a range switch, a tab or a checkbox often changes nothing else on the
screen, so without the state a green tap proves nothing. `assertId` reads it once;
`waitForId` waits until the element is in that state and, on timeout, says
`'week-tab' is not selected after 10s` when the element was there in the other
state. Only `true` or `false`, only on these two steps; anything else is refused
before the run. Android reads the node's `selected` and `checked` attributes,
which React Native sets from `accessibilityState`; `checked` counts only on a
node marked `checkable`, so a plain view fails `"checked": false` by name
(`has no checked state`) instead of passing it. iOS reads the `Selected` trait
and, for checked, the part of the value React Native builds from the role and
the state (`checkbox, checked`, `radio button, unchecked`) that is checked,
unchecked or mixed, or a switch's 1 and 0; a value in another language reads as
no state. A mixed checkbox is `partly checked` on iOS and has no checked state
on Android, where React Native marks only true and false as checkable.
`"selected": false` passes on any element that carries no selected state - a
wrapper with the id while the state sits on a child, too - so it proves
something only next to a `"selected": true` on its neighbour. The iOS half is written from the idb and React Native sources and has not
been run on a simulator yet.

`"expanded"` takes the same two steps and the same two values, for a section
or an accordion row that a tap opens and closes:
`{"do":"assertId","value":"card-disclosure","expanded":true}`. React Native sets
it from `accessibilityState.expanded`, and the two platforms carry it
differently. Android has no attribute for it: an expanded node offers the
accessibility action `ACTION_COLLAPSE` and a collapsed one `ACTION_EXPAND`. A
uiautomator dump does not list actions, and the screen helper lists them only
when asked to, so a step with `"expanded"` asks for them on its own reads and
puts the setting back after each; no other step pays for it. A node with
neither action has no expanded state and fails both values by name; a node
with both (the app also declares them in `accessibilityActions`) cannot be
told and fails both too; a read with no actions in it at all - a run without
the helper, or a helper that does not know the setting - fails by name instead
of passing. iOS has the word `expanded` in the value, and only when the section
is expanded: a collapsed section adds nothing, the same as an element with no
such state. So on iOS `"expanded": false` passes on any element without the
word, and proves something only next to an `"expanded": true` on the same
element; on Android the same step fails by name on an element with no state.
Only the English word is read: on a device in another language an expanded
section reads as collapsed - `true` fails, `false` passes. Written from the
helper (appium-uiautomator2-server v10.6.6) and React Native 0.81 sources,
not run on a device yet.

The step sees only what outlives one poll - the sleep plus the lookup itself,
about a second on a device. Wait for a state that stays, not for something that
flashes: a toast that shows for two seconds will be caught some runs and missed
in others.

One consequence of following the assertion's rules: `waitFor` and the locator
after it do not compare the same way. `waitFor "Log Water"` wants that whole
label, case as written, while `tapText "log water"` matches a substring, folds
case, and also looks at the element's id. Write the label the way the screen
shows it and both are happy.

### Wheel pickers

A wheel - an iOS date picker in a modal, a time picker, a `UIPickerView`, an
Android `NumberPicker` - has no id, and only the row next to the selected one is
in reach of a tap. `turnWheel` turns one by a number of rows:
`{"do":"turnWheel","wheel":2,"value":-1}` is one row up on the second wheel.
Wheels are counted top to bottom, then left to right; in an en_US date picker 1,
2 and 3 are month, day and year. Minus is up, towards the earlier rows, plus is
down; 0 and more than 150 are refused before the run. Both may come from
variables, so a flow can carry the distance its preconditions worked out:
`"value": "${DAY_BY}"`.

The step taps the row next to the selected one once per row and reads the wheel
after every tap. It counts rows rather than looking for a value because iOS does
not report the value: each wheel is a slider whose value is its row number, and
the text on the wheel is nowhere in the tree (an iOS 26.5 simulator says 5002
for November, 4993 for the 3rd, 2025 for the year 2026). So on iOS every tap has
to move that number by exactly one in the direction asked. A date picker with a
maximum refuses a day past it and jumps back, and the step fails by name, `wheel
2 went from '4993' to '4993' on row 1 of 1 - it did not move`, rather than count
a row the picker did not take. On Android the step reads the text of the
`NumberPicker` and wants it changed.

What the wheel ends on is the flow's to check, on the field the picker writes to
once it is closed: `turnWheel` proves the wheel moved as asked, the field proves
the date. Turn the wheels in an order every step of which is a valid date: a
date picker clamps the day when the month has fewer days, and refuses a date
past its maximum. For a date in the past, from today: the day to 1, then the
year, then the month, then the day to the one wanted.

Measured on an iOS 26.5 simulator (iPhone 17 Pro) on a date picker and a
`UIPickerView`, and on an API 35 Android emulator with animations off on three
`NumberPicker` wheels (month as text, day, year): the wheels turned to a date
and the screen read back, a row past the end or the maximum refused by name. A
row cost about ten seconds on that simulator and one to two on that emulator,
most of it the read.

### A place on the screen, and a swipe

Most steps name an element. A few have no element to name: a tap outside a
dialog to close it, a swipe down from the top of a list to refresh it. Those
take a point, and a point is written in one of two ways:

- pixels, `{"do":"tap","x":201,"y":812}` - a point recorded on a screen. It is
  scaled from the screen it was recorded on (402x874 points unless
  `YUKTI_DEVICE_PT_W`/`H` say otherwise) to the one the run is on, in
  proportion. `YUKTI_TAP_SCALE=0` replays it as written. A number taken from
  an Android dump is scaled all the same: 540 on a 1080 px screen lands at 1450.
- a share of the screen, `{"do":"tap","x":"50%","y":"80%"}` - a point
  described, written by hand. It is taken of the screen the run is on, pixels on
  Android and points on iOS, and never depends on the recording basis or on
  `YUKTI_TAP_SCALE`. `100%` is the last pixel (point on iOS), not the one past
  the edge.

Both are proportional to the screen, so neither keeps a point on a control that
is laid out at a fixed distance from an edge - for that, name the control.

The two may be mixed in one point (`"x":"50%","y":300`). A share is a whole
number from 0 to 100; `"150%"`, `"12.5%"`, `"abc"` or a missing `y` are refused
before the run, with the key and what was written. `tap` and `clearText` read a
point this way, and so does `swipe`:

    {"do":"swipe","x":"50%","y":"25%","toX":"50%","toY":"70%"}

is one swipe from the first point to the second - here down the middle, from a
quarter of the height to seven tenths, a pull that refreshes a list whose top is
in view. `scroll` has four fixed directions and `scrollToText` swipes until a
text is in view; `swipe` is the gesture that is neither, and it does not look
at the screen before or after. A swipe that starts and ends at the same point is
refused: that is a press. Keep it off the edges: a swipe from `0%` or `100%`,
or from the strips along the sides, starts a system gesture (back, the
notification shade, home) instead of reaching the app.

The finger moves at the speed `scroll` uses, and the duration is always given to
the tool rather than left to it. On Android it is 3 ms for every 4 pixels, and
never less than 300 ms; `input swipe` lets go at the speed it moved, so the
list may run on after it. On iOS it is `YUKTI_IOS_SWIPE_PT_S` points a second
(150), at least 0.3 s, the speed `scroll` uses there: left to idb a swipe often
did not move the list at all, and one faster than about 175 points a second
flings it. So the same step is a drag on iOS and may fling a little on Android.
A flick - a sheet thrown away, a carousel flung past one page - cannot be
written yet; a duration can be added when a step needs one. A keyboard that is
up is closed first, as for `scroll`, because its keys would take the touch;
closing it can move what is under the point. The line in the
run says where the finger went and for how long: `swipe 540,600 -> 540,1680 in
810 ms`.

From the command line, `yukti tap 50% 80%` and `yukti swipe 50% 25% 50% 70%`
take the same forms; there, pixels are the device's own and are not scaled, as
`yukti tap` always took them. A share there is new: the command line never
scaled, so it had no way to say "the middle" on an unknown screen.

When the screen size cannot be read, a share is of the recording basis (402x874)
and the run warns once; on Android that puts `"50%"` at 201 pixels.

There is no named pull-to-refresh step: where the pull has to start - below a
header, inside the list - differs from app to app, and the swipe above says it.

Covered by the engine's tests against a fake adb and a fake idb; not run on an
emulator or a simulator yet. The iOS half is written from idb's documentation.

### Starting a flow from a known state

A flow inherits whatever the flow before it left behind: the session, the
onboarding it already dismissed, cached content, a half-filled form. That is
what makes a flow green on its own and red in the suite, and the report cannot
explain it. `launch` does not drop that state - on Android it goes through
`monkey`, which brings a running app to the front - and `install` keeps the data
of the previous install on purpose.

```json
{"do":"stopApp","value":"qa"},
{"do":"clearState","value":"qa"},
{"do":"launch","value":"qa"}
```

Both steps take the **variant name**, the way `launch` does, so the package and
the bundle id come from `yukti.config.json` and never from the flow file.

`stopApp` force-stops the app, and fails when the package named by the variant
is not installed - `am force-stop` answers the same way for a typo as for a real
package, so the step checks first.

`clearState` wipes the app's data and stops it, so the next step has to be a
`launch` - the app is not running after it. It also drops the runtime
permissions the app was granted, which is the point worth planning for: after it
the app is in its first-launch state, permission dialogs included, and a flow
that used to run past them has to dismiss them again.

`clearState` is Android-only for now (`pm clear`), and a flow that reaches it on
iOS fails rather than doing nothing: reinstall the app between flows there.
`stopApp` works on both, and on iOS an app that was not running is a warning,
not a failure - that is the state the step exists to reach. On iOS that warning
currently covers any refusal from `simctl`, a simulator that is not booted
included, so read a warning there as "not stopped, reason unknown". The iOS half
of both steps has not been exercised on a Mac.

### The background, and a restart that keeps the data

`launch` starts the app, `stopApp` stops it and `clearState` wipes it. Three
steps sit between (#53):

```json
{"do":"background","value":5},
{"do":"foreground"},
{"do":"relaunch"}
```

They act on the app of `$YUKTI_VARIANT`, as `openUrl` and `setPermission` do -
`background` carries its seconds in `"value"`, so none of the three takes a
variant name.

- `background` presses Home and holds the app there for `"value"` whole seconds
  (none: 0, at most 600). The app stays in the background after the step: what is on the
  screen now is the home screen, and a `foreground` brings the app back.
- `foreground` brings the running app back to the front. A return is a return to
  the same process: when the app comes back with another pid, the system stopped
  it while it was away and the command started it afresh, and the step fails
  rather than let the flow check a cold start as a resumed one. An app that is
  not running is not started, and one already in front fails too - nothing was
  brought back.
- `relaunch` stops the app and starts it again with its data kept - the user who
  swipes the app away and opens it again. It fails when the app in front is the
  same process as before: then nothing was stopped. It is not `clearState`: the session,
  the settings and the cache survive, which is exactly what a test of them
  needs.

Each step asks the device afterwards which app is in front, and fails with what
is there. On Android that is the window with focus (`dumpsys window`); Home is
the key code and coming back is the launcher intent `launch` already sends,
which resumes the task that is there; `relaunch` is the force-stop of `stopApp`
followed by that intent. On iOS it is the root element of the tree, whose label
is the app's display name while the app is in front and blank on the home
screen; the name is read once from the installed build's `Info.plist`, so the
config needs nothing more than the bundle id. Home is `idb ui button HOME`, back
is `simctl launch` of the running app, and `relaunch` is `simctl launch
--terminate-running-process`. A `simctl launch` straight after Home exits 0 and
prints a pid while the home screen stays in front (measured on iOS 26.5), so
`foreground` launches once more when the first did not bring the app, and fails
after the second.

Neither half has been run on a device by the engine yet: the Android half is
built from the commands `launch` and `stopApp` already send, the iOS half from
the documentation and that one measurement, and the engine's tests drive both
through fakes.

### The notification shade

```json
{"do":"openNotifications"},
{"do":"waitFor","value":"Test reminder","timeout":30},
{"do":"tapText","value":"Test reminder"}
```

`openNotifications` opens the notification shade, `closeNotifications` closes it
(#252). While it is open the screen a step reads is the shade, so the steps that
look and tap work in it as they do in the app. A tap on a notification closes the
shade and opens the app. On Android a flow that opened the shade and stopped before
`closeNotifications` has it closed at the end, after the screenshot of the failure;
on iOS nothing closes it. Android: `cmd statusbar expand-notifications` and
`collapse`, and the tree is read afterwards to see that the shade came or went.
iOS: a swipe down from the top edge and up from the bottom one, and the root of
the tree has to change its name. Measured on an Android 15 emulator over an app:
open, close, close again, a tap on a text message's notification (its app came to
the front), and a flow that failed with the shade open, which was closed at the
end. Not measured: a tap on one line inside a collapsed group of notifications.
The iOS half has not been run on a device yet; the engine's tests drive it through
fakes.

### The state of the system: prepare and teardown

`stopApp`, `clearState` and `launch` bring the app on the device to a known
state. The account it signs into, its records and its flags are whatever the
last run left, so a test that needs an account which has never been through
onboarding cannot be written with them, and a preparation done by a script
outside the tool does not show in the report: when it fails, the flow fails as
if the app did (#55).

A flow file may say what it needs from the system it talks to:

```json
{ "name": "first sign-in",
  "prepare": [
    { "fixture": "fresh-account", "with": { "plan": "basic" },
      "bind": { "TEST_EMAIL": "account.email", "TEST_PASSWORD": "account.password" } }
  ],
  "teardown": [
    { "fixture": "delete-account", "with": { "email": "${TEST_EMAIL}" } }
  ],
  "steps": [ ... ] }
```

and the config says where the fixtures are:

```json
"fixtures": { "url": "https://qa-fixtures.example.com/", "secret": "FIXTURES_TOKEN" }
```

at the top level or on a variant (the variant's wins), the way `urlBase` is.

- A call is a POST of `"with"` as JSON to the address plus the fixture's name
  (`.../fresh-account`). The project's service decides what a fixture does; the
  tool knows only names.
- `"bind"` takes fields of the answer, a dotted path for a nested one, into flow
  variables. The steps use them like any variable, and a bound value wins over
  one exported with the same name: it is the state this run made. A later call
  of `"prepare"` and the `"teardown"` may use what an earlier call bound.
- The address comes from the config, never from the flow file. `"secret"` is
  the **name** of an environment variable, and its value goes in
  `Authorization: Bearer ...`; a secret is never written in a file that lives in
  a repository. The address has to be https (http only to localhost), and a
  redirect is not followed: the secret goes nowhere the config did not name.
- The request carries the device's time zone in `X-Device-Timezone` (Android:
  the device's own; iOS: the Mac's, which the simulator keeps). A record "for
  today" made in the zone of a CI runner lands, around midnight, on another day
  than the one the app shows.
- `"teardown"` runs whatever the outcome - after a pass, a failure or a blocked
  flow - and every call of it runs even when one before it failed. Only a flow
  refused, or stopped from outside, before it called `"prepare"` or ran a step
  (a typo in its first step, a variable that is not set) makes no teardown call:
  it changed nothing. The console says `teardown skipped: the flow did not
  start`. A call that
  needs a value no fixture bound is not made. A teardown that failed is said on
  the console and kept in the results as `<system-err>` (beside the notes on the
  app's threads of a flow that passed, if any); it does not change the outcome.
- The step `fixture` calls one fixture in the middle of a flow, under the same
  rules: `{"do":"fixture","value":"change-weight","with":{"kg":70}}`. It binds
  nothing - the steps after it are built before it runs.

**Blocked, not failed.** A preparation that did not give its state means the
flow did not run. When a fixture does not answer, answers other than 2xx or
leaves out a field the flow binds, or the secret is not set, the flow is
skipped with the reason `blocked:`: every step is listed as not run, the results
say `<property name="outcome" value="skipped"/>` with the reason next to it, and
the run ends with status 0, as a flow cut short by `platform:` (#51) does. A
mistake the author can fix - a fixture name that is not a name, a config with no
address, a variable nobody sets - is a red, as any other mistake in a flow file.

A fixture moves the system forward, not back: "an account that has not been
through onboarding" cannot usually be restored through an API, so a fixture
creates a new one on every run rather than resetting an old one. There is no
step that runs a shell command, on purpose: a flow file is input, and a fixture
call whose address it cannot choose does not turn it into code run on the
machine.

### Permissions before the app starts

A permission is the first branch of an app that asks for one, and a run used to
meet whichever state the device was left in - a pass did not say which branch it
took, and a suite that grants everything up front cannot reach the denied one
(#51). `setPermission` sets one permission of the app of this run
(`$YUKTI_VARIANT`, as for `openUrl`) before it starts:

```json
{"do":"stopApp","value":"qa"},
{"do":"setPermission","value":"notifications","state":"denied"},
{"do":"setPermission","value":"camera","state":"granted"},
{"do":"launch","value":"qa"}
```

`"state"` is `granted` (allowed, no dialog), `denied` (refused, and the system
does not ask again) or `unset` (not asked yet: the app's request brings the
dialog up). The permission has one name for both platforms: `notifications`,
`camera`, `microphone`, `location`, `photos`, `contacts`, `calendar`, `motion`,
`reminders`, `health`.

- **Android**: `pm grant` / `pm revoke`, and for `denied` the `user-set` and
  `user-fixed` flags, which is what "don't ask again" leaves; `granted` and
  `unset` clear them. Only the permissions the app's manifest asks for are set:
  `location` is fine and coarse, and an app that asks for fine only gets fine;
  `photos` from Android 13 is images and video.
  None asked for is a failure - the app has no such permission to be in any
  state. After the calls the state is read back from `dumpsys package` (granted,
  and the flags, for User 0, the user pm acts on), and a permission that did
  not take it is a failure: pm's silence is not proof. A device with several
  users is not measured yet. The flags came with Android 13 (API 33); before it only
  `granted` is set, and `denied` and `unset` are skipped as below. `health`
  sets every Health Connect permission the app asks for (Android 14 and later;
  that pm sets those is from the sources and not measured yet). A name with a
  dot is Android's own, which is how a partial grant is written - under a
  platform condition, next to the iOS step, so that one suite runs on both:

  ```json
  {"do":"setPermission","value":"android.permission.health.READ_STEPS","state":"granted","when":{"platform":"android"}},
  {"do":"setPermission","value":"android.permission.health.READ_HEART_RATE","state":"denied","when":{"platform":"android"}},
  {"do":"setPermission","value":"health","state":"granted","when":{"platform":"ios"}}
  ```
- **iOS**: `xcrun simctl privacy grant|revoke|reset` for photos, location,
  contacts, calendar, microphone, motion and reminders. Camera, notifications
  and health are not among them, and go through `applesimutils`, an optional
  tool that `yukti doctor` reports on (`brew tap wix/brew && brew install
  applesimutils`); without it those three stop with that hint. applesimutils
  restarts SpringBoard to apply the change, which takes a few seconds before the
  launch, and its health setting covers all of Health at once. On iOS the state
  is not read back yet: the step trusts the exit status of simctl and
  applesimutils.

A permission the platform or its version does not have - notifications before
Android 13, reminders on Android, an Android name on iOS - is not a failure:
the step and the rest of the flow are skipped, each with a `skipped` message
that starts with `platform:`, and the run ends with `flow skipped from step N`
instead of `flow complete`. The exit status is still 0 and the JUnit file has
no failures: a flow-level "skipped" status is #55, and until it lands a report
that counts only failures shows such a flow as green - read the skipped count.
Revoking a permission kills a running app on both platforms, and on iOS
applesimutils restarts SpringBoard whatever the state, so the step goes before
`launch`; such a step is also what a failure after it names as the one that
stopped the app, where a grant on Android is not. Both halves are
written from the platform documentation and not measured on a device yet.

`openUrl` opens a screen of the app under test by its key - `home`, `cart` -
instead of walking to it. It is the cheap way back to a known screen:
measured on one app on one Android 15 emulator, two runs each, an address reaches
the home screen in 3.7 and 5.2 seconds where `stopApp` + `launch` + `dismiss` +
`waitForId` takes 34.3 and 33.7 - and the address also resets the scroll position
of every tab, which tapping a tab does not. Those figures are for an app already
running; an address handed to a stopped app is a cold launch through the same
intent, with everything a launch puts on the screen.

What it promises is delivery, not arrival, and both halves of that matter. An
address the app does not route is still answered `Status: ok` by the device -
measured - and the app stays where it was. And arrival is later than the step:
`am start -W` returns once the launch has settled, which for an app already
running is at once, before the app has navigated. So the step after `openUrl` is
a `waitFor` or a `waitForId` for something on the screen you expect; an
`assertText` placed there races the navigation and goes red on a slow device with
nothing in the report to say why.

A flow says where to go and never in which environment. The address is built
here, not written in the step: the variant's `"urlBase"` (or one at the top level,
for a project whose builds share a scheme) plus the key. A project that wants its
paths in one place adds a `"urls"` table to the config and the key is looked up
there, so a route the app renames is one line to change instead of one per flow
that used it. The table is all or nothing: once it exists, a key that is not in it
stops the step, because falling back to the key as a path would open the address
nobody asked for and report success. Without a table, the key is the path, which
is where a project starts - and that path is what the results file records, so a
project that puts a `${VAR}` in it puts the substituted value there too.

```json
"urls": { "home": "home", "cart": "cart", "order": "orders/latest" },
"variants": {
  "qa":   { "urlBase": "myapp://" },
  "prod": { "urlBase": "myappprod://" }
}
```

The app it hands the address to is the one this run is driving, `$YUKTI_VARIANT`,
not an app named in the step: the address is the object here, the way the variant
is the object of `launch`. This has one sharp edge worth knowing. `$YUKTI_PLATFORM`
alone is enough for the rest of a run, and it is not enough for this step: with
no variant named, `openUrl` stops rather than guess. Worse, a variant left over
from an earlier run is not detected by anything - `up` and `launch` record which
variant they were for nowhere - so a stale `YUKTI_VARIANT=android-qa` on a device
that also carries the prod build will hand the address to the qa app, bring it to
the front, and let the rest of the flow assert against the other build in the same
UI. The console line names the package the address went to; read it when a run
looks right and measures wrong.

The package is named in the intent on purpose: a device carrying two builds of the
same app has two apps claiming one scheme, and an unaddressed intent opens a
chooser the flow would sit in front of until it timed out. On iOS `simctl openurl`
takes no bundle id, so there the system resolves the scheme and that hazard is
open; the iOS half has not been exercised on a Mac.

The address is printed whole, on purpose: when a step fails, the address it was
refused is the first thing a reader needs, and a step that hid half of it would be
a step that has to be re-run by hand to be understood. What the results file holds
is the step's own value - the key, when there is a `urls` table, and the path as
written when there is none, after `${VAR}` has been substituted into it. So the
rule is on the author, not on the tool: no secrets in an address. A one-time code
or a reset token belongs in a fixture the test sets up, not in a link a flow file
carries - and if one ever has to travel that way, it travels through a variable
whose value the run keeps out of the flow file, and the run log is then as
sensitive as the token in it.

### A block several flows share

`clearState` above makes every flow start from a clean app, which means every
flow has to sign in — and the sign-in is then copied into forty-five files and
edited in forty-five files the day that screen changes. `include` runs the steps
of another flow file in place:

```json
{ "do": "include", "value": "blocks/sign-in.json",
  "with": { "TEST_EMAIL": "beth@example.com" } }
```

The path is relative to the file that includes it, never to the directory the run
started in: a suite is moved and copied as one tree. The block is an ordinary flow
file and runs on its own — that is how it is debugged, and the recorder can write
it like any other flow.

`"with"` is read in the caller's scope and applies inside the block only, so the
same block signs in as a different account from a different flow, and
`${TEST_PASSWORD}` inside it still comes from the environment when the include
says nothing about it. A name that is in neither stops the flow before its first
step and says where to pass it.

Its steps are ordinary steps. They are numbered in sequence with the flow's own,
the console prints them the same way, and each is one testcase in the JUnit file.
The testcase of a block step names the block: `03 [blocks/sign-in.json] type 22
chars`. A step of the flow file itself keeps its name, `05 assertText Today`, so
two flows that include the same block no longer show its steps as their own.
That end-to-end number is not the number to look for in a file, so a failure adds
where the step was written - `cannot read the screen - see the error above (block
'blocks/sign-in.json', step 4)` - and a step of the flow itself that sits after a
block says `(step 2 of this flow file)`. Both the console line and the JUnit
failure carry it, whichever way the step failed.

A step with a `"title"` is named by its title instead of its verb, and the
value follows it the way it is shown without a title:
`03 [blocks/sign-in.json] enter the password: 22 chars` rather than
`03 [blocks/sign-in.json] type 22 chars`, and a failed or skipped step the same
way. A block included twice with different `"with"` values shows each value
in its own testcase. The title changes nothing about how the step runs, and it
is printed as written: a `${VARIABLE}` in it is not expanded, so a title cannot
carry a secret into the report.

A `${VARIABLE}` in the path expands like one in any other value: `${BLOCKS}/sign-in.json`
works, and an unset name stops the flow before its first step like any other.

Nesting stops at a block inside a block; a file that includes itself and a circle
of files fail before the run starts, with the chain printed - `a.json -> b.json ->
a.json`. The chain prints each name the way the include wrote it, so a block one
directory down closes the circle as `../a.json`, which is what it had to
write. A block reached through a symlink resolves its own
includes next to the real file, not next to the link.

Two flows whose files have the same name write the same JUnit file, because the
report is named after the file and not after its directory. Keep block names
distinct from flow names.

### Failure or error: fix the app, or restart the device

The JUnit file tells two kinds of red apart, so neither a report nor a wrapper
has to parse the message for it:

| In the file | Means | Examples |
|---|---|---|
| `<failure type="StepFailed">` | the app did not do what the step expected | an element not on screen, a text that differs, typed characters that did not arrive |
| `<failure type="AppGone">` | the app of the run was not running when the step failed, and no step of the flow had stopped it | a crash, a key press that closed the app's only screen |
| `<failure type="FlowFailed">` on `00 flow` | the flow file itself | a file that is not valid JSON, a variable that is not set |
| `<error type="DeviceError">` | the device or the engine, on a step | the screen could not be read after the retries, the screenshot was not taken |
| `<error type="FlowError">` on `00 flow` | the device, before a step was counted | a `when` read the screen and could not |

Only what the engine knows for sure is an error. An element that is not there
is a failure even when a system dialog hid it: the engine cannot know whose
dialog it was. For the same reason an app that is running but not in front is a
`StepFailed` with the window that is in front named first: that window may be
one the flow meant to open. A step that polls and misses one read, then reads the screen and
does not find the element, is a failure too - it failed on what it saw. A
screenshot name the engine refuses (`..`) is the flow's mistake, a failure. A
screenshot that cannot be written where it was named counts as not taken, an
error: the engine does not tell the two apart.
The exit status is 1 for both kinds; tools that count reds by `<failure>` have
to count `<error>` as well.

### Steps that did not run

A flow stops at its first red step. The steps after it are in the JUnit file all
the same, so that a report says what was left unchecked: each is a `skipped`
testcase named as if it had run - number, block, title - with the message

- `not run: step N failed` - step N is the red one, a step stopped by a time limit
  or Ctrl+C included;
- `not run: the flow stopped before step N` - no step failed: a `when` could not
  read the screen, or the flow was stopped between two steps, and the red is on
  `00 flow`.

A step under a `when` that was never asked is `not run` too, without the
condition. `condition not met:` stays the message of a step a condition switched
off, `optional wait ended` of a wait that ran, `platform:` and `blocked:` of a flow
cut short without a red. All of them are in the suite's `skipped` count: to count
the steps left unchecked by a failure, count the messages that start with
`not run:`. A flow that passed has none. A flow refused before its steps were
built - a file that is not valid JSON, a variable that is not set, a preparation
the author has to fix - has only its `00 flow`: there is no list of steps yet.

### What a failed flow leaves

Beside `<flow>.xml`, a flow whose step failed - or whose `when` could not read
the screen - leaves:

- `<flow>-fail.png` - the screen when the run stopped, taken by `screencap` on
  Android and `simctl io screenshot` on iOS. It gets 10 seconds; a device that
  does not answer leaves no picture and the line `screen not captured: no answer
  in 10 s` instead.
- `<flow>-fail.xml` (Android) or `<flow>-fail.json` (iOS) - the last screen tree
  a step of the flow read. Only steps that look for something read the screen; a
  tap by coordinates does not, so after a failed tap the tree is older than the
  failure, and the result says `tree: <file> (read by step N)`.

Both are named in the failure message of the JUnit file and listed in its
`system-out`. Neither replaces the message: what could not be captured is one
more line under it. A flow that passes, or `flow --check`, leaves neither.

The failed flow also asks the device about the app of the run - the variant in
`$YUKTI_VARIANT`, its `package` or `bundleId` in the config (#63):

- `the app <id> is not running: it was gone when the step failed` - the first
  line of the message, and the type `AppGone`. When the last step that starts or
  stops the app (`launch`, `openUrl`, `stopApp`, `clearState`) was a stop, the
  flow stopped it itself: `app: <id> not running - stopped by step N`, and the
  type stays `StepFailed`.
- `the app <id> is running but not in front: <package>/<activity>` - the first
  line, type `StepFailed`. Android only: iOS gives no cheap answer to which app
  is in front, so there the check is running or not.
- `app: <id> running, in front` (iOS: `app: <id> running`) - a line under the
  message: the check ran and found nothing.
- `app state not read: <why>` - no answer, no focused window, a focused window
  with no package (a popup, a toast), or the system's crash dialog of the app
  (the activity under it is still the app's, so it is not taken for "in
  front"); nothing is concluded.
- `app: not checked - <why>` - no `$YUKTI_VARIANT`, no config, or no
  `package`/`bundleId` in the variant.

and keeps what the device logged about a crash since the flow started:

- `<flow>-crash.txt` (Android) - `logcat -b crash` from the start of the flow on
  the device's clock: every crash in that time, not only the app's, the way the
  device wrote it. `crash log: none since the flow started` when it is empty.
- `<flow>-crash.ips` (iOS) - the newest crash report in
  `~/Library/Logs/DiagnosticReports` (or `$YUKTI_IOS_CRASH_DIR`) written since
  the flow started that names the bundle. The simulator writes it seconds after
  the crash: `crash log: no crash report yet in DiagnosticReports` may only mean
  it was not there yet.

The crash log is masked like the tree, by what the flow typed - four characters
or more, without regard to case - and by nothing else: a message the app built
from what was on screen or came from a server is kept as the app wrote it.
`crash log not read: <why>` says that the device did not answer, never that
there was no crash. All these questions share one budget of 10 seconds; a
device that did not answer the screenshot is not asked, and one that did not
answer a question is not asked the next. The iOS half is written and not
measured.

The tree is masked. A password field shows `[N chars]`. Text the flow typed shows
`[typed]` wherever it appears - unescaped first, without regard to case - and a
text field is masked whole when it holds four characters of a typed value in a
row, or at least half of the value in order: an emulator under load drops keys,
a field emptied short of the end keeps the beginning, and a field typed into
again keeps pieces of every attempt.
A typed value under four characters is masked only as the whole text of a field.
The rule errs on the side of hiding: the hint of an empty field whose letters
come in the same order in a long typed value may show as `[typed]` too.
The screenshot is NOT masked: Android shows the last character of a password for
a moment, and an address typed into a field is on screen as typed. Treat the
pictures as you treat the screenshots a flow takes itself.

### A video of the flow

`YUKTI_RECORD=1` films every flow and keeps the film of a failed one beside its
screenshot (#115); unset or `0` films nothing. Any other value is refused, by
`flow --check` too, so a typo does not quietly turn the films off. `--check`
never films.

- The film starts before the first step and stops first thing when the flow
  ends - before the teardown and before the screenshot, so it ends where the
  flow ended. A flow stopped by a time limit, Ctrl+C or a cancelled job (#250)
  keeps its film like any failed flow.
- Android: `screenrecord` on the device. It stops by itself after 180 seconds,
  so the next part starts: `<flow>-fail.mp4`, or `<flow>-fail-1.mp4`,
  `<flow>-fail-2.mp4` ... when there was more than one. At most 20 parts; a
  second or so is lost between two parts.
- Android bit rate: 4 Mbit/s, `YUKTI_RECORD_BIT_RATE` in bits per second
  (`4000000`; the short form `4M` is refused, not every Android reads it).
  screenrecord's own default is 20 Mbit/s since Android 8.1 - up to 150 MB a
  minute of a moving screen; at 4 Mbit/s it is 30 MB at most. iOS has no such
  setting: `simctl` takes none.
- iOS: `simctl io recordVideo`, one file.
- Written, not run on a device: the cases run on the fake `adb` and `xcrun` of
  `tests/fake-sdk`, on both platforms. A recording has not been taken on an
  Android device or emulator, nor on a Mac.
- The recorder is told to stop with SIGINT, which makes it write the end of the
  file, and gets 10 seconds (`YUKTI_RECORD_WAIT_S`) to do it. One that does not
  finish is killed, and the result says its last part may not play. A device
  that does not answer the stop can hold it about 7 seconds longer than that. The stop
  comes before the screenshot; when it took a second or more, the result says
  how long.
- The parts come off the device after the screenshot, each in 60 seconds
  (`YUKTI_RECORD_PULL_S`), all of them in twice that. A flow that passed or was
  skipped keeps no film: its parts are removed from the device and never copied.
  A flow blocked by its preparation, which ran none of its steps, is not filmed.
- A recorder that does not record - no `screenrecord`, an encoder that refuses,
  a part that ends at once - is tried once, and the result says why in
  `video: ...` lines; the flow fails or passes as it would have. Parts a killed run
  left on the device are removed when the next film starts.
- The film, like the screenshot, is NOT masked: what was typed is on it.
- `screenrecord` is stopped by its name. Do not run another screen recorder on
  the same device while `YUKTI_RECORD=1` is on - the stop ends both.

The CI template (`examples/ci/yukti-qa.yml`) records differently: one video of
the whole run, iOS only, stopped with `kill`. It is left as it is; with
`YUKTI_RECORD=1` the failed flow's own film is in the results directory.

### A step that only runs sometimes

`"when"` on a step, or on an `include`, says under which conditions it runs:

```json
{"do":"tapText","value":"Accept","when":{"visible":"We use cookies"}},
{"do":"tapText","value":"Allow","when":{"platform":"android"}},
{"do":"include","value":"blocks/consent.json","when":{"notVisible":"Today"}}
```

`visible`, `notVisible`, `visibleId`, `notVisibleId`, `zeroSizeId`, `platform`;
several in one `"when"` all have to hold. On an `include` the condition is answered once, before
the block starts, and covers all of it: asking again at each step of the block
would run half of it as soon as its first step changed the screen - the dialog is
dismissed, so the rest of the block is skipped.

A condition that does not hold **skips** the step. The skip is loud: a `~` line
in the console naming the condition, and a `skipped` testcase in the JUnit file
with the same words. The step keeps its number - the numbering runs end to end
and a skipped step that gave its number away would move every step after it.

A condition that **cannot be answered** stops the flow. That is the whole reason
conditions and the negative assertions arrived together: an unreadable screen
answers "is this visible?" with "no", and a suite that accepts that answer
switches parts of itself off and stays green.

A condition on the screen reads it once, and while the steps after it are
skipped one after another, their conditions answer from that same read - a
skipped step touches nothing. The first step that runs drops it, and the next
condition reads the screen again. A condition on `platform` alone reads
nothing. On iOS, where a read takes seconds, this is what keeps a block of
guarded dialogs cheap when none of them is up.

`visible` and `notVisible` ask the same oracle as `assertText` - perceivable
text, whole label, case as written - and `visibleId` / `notVisibleId` the exact
id. That is stricter than `tapText`, so a condition can skip a step `tapText`
would have found; the `~` line and the `skipped` entry are how you see it happen.

`zeroSizeId` holds when an element with this id is in the tree at zero area,
on the screen or not, and no element with the same id can be tapped instead.
`notVisibleId` cannot tell that apart from an id that is not there at all; this
can, so a flow can run a recovery step for exactly that case:

```json
{"do":"waitForId","value":"chat-button","timeout":20,"optional":true},
{"do":"include","value":"blocks/remount.json","when":{"zeroSizeId":"chat-button"}},
{"do":"waitForId","value":"chat-button","timeout":40}
```

`platform` is `ios` or `android` against the platform of the run, and the skip
line names that platform: `skipped: platform 'android' (this run: ios)`. The run
says which platform it resolved and where that came from on its first line (see
"Which platform"), so the two lines together explain a step that did not run.

`optionalTapText` and `dismiss` stay as they are. What is new is that the same
thing can be written in the flow file, with the label in the file instead of in
the engine: `{"do":"tapText","value":"Skip","when":{"visible":"Skip"}}`.

## CI (every PR)

Copy `examples/ci/yukti-qa.yml` (iOS, macOS runner) and/or
`examples/ci/yukti-qa-android.yml` (Android, Linux runner with an emulator) into
the app repo's `.github/workflows/`, add `TEST_EMAIL` / `TEST_PASSWORD` repo
secrets, and each PR gets pass/fail + an artifact `yukti-qa-<platform>-<variant>`:
`results/` (JUnit per flow, the screenshot and the tree of a failed flow) and
`shots/` (plus a video on iOS). The Android variant needs `"platform": "android"`
and `"package"` in `yukti.config.json`, and an APK that carries its JS bundle -
a React Native debug build waits for Metro, which the job does not run, so use a
release-type task signed for tests or `debuggableVariants = []`; a run started
by hand can take an APK built elsewhere (`apk_url`, Android only). Add the `prod` variant to the matrix once a prod
test account exists.

## Gotchas baked in (so you don't hit them)

- **Signing:** YUKTI ad-hoc signs the sim build so Firebase/keychain works. An
  unsigned build silently 401s every authenticated call (`-34018` keychain). Never
  build with `CODE_SIGNING_ALLOWED=NO`.
- **Node:** pinned to 22 — RN/Metro breaks on newer Node.
- **Device-only libs:** vendor SDKs without an arm64-sim slice (ML Kit, some BLE
  SDKs) break the link. `yukti scan` lists them; add to `excludeIosAutolink`.
- **Arch:** Apple-Silicon sims need arm64; YUKTI forces it.
- **Typing:** char-by-char (idb bulk-type drops characters).

## Prod testing note

Testing a `prod` build hits **live production data**. Use a dedicated prod test
account and keep destructive flows out of the prod matrix, or point them at a
disposable account.
