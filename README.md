# lanscape-awdl-helper

Smoother Wi-Fi on a Mac while your app needs it, by managing **AWDL** (Apple Wireless Direct Link) for you:
off while it matters, back on when it doesn't. You can embed it in any macOS app (MIT licence). It was made for
[Lanscape](https://lanscape.page), which shows a Mac's displays on other computers over the network.

## The problem

AWDL is the Wi-Fi link behind AirDrop, Universal Control, Sidecar, AirPlay to nearby devices and other features
that find nearby Apple devices. While `awdl0` is up, the Wi-Fi radio leaves your network's channel for ~90 ms, two
to four times a second, to meet those devices. That happens even when nothing is using it. Anything real-time over
Wi-Fi stutters: screen sharing, game streaming, video calls.

Measured with Lanscape on an office Wi-Fi network (a Mac on Wi-Fi streaming 1080p60 to a wired PC):

| | AWDL on | AWDL off |
|---|---|---|
| Picture frozen | 20–40% of the time | 0–2% |
| Frames shown | 40–49 fps | 56 fps |
| Pings to the router over 30 ms | 13–27% | under 1% |

`sudo ifconfig awdl0 down` fixes it, but macOS turns AWDL back on whenever a feature asks for it, and turning it
off needs root.

## What's here

- **`AWDLKit`**, a Swift package for your app (no privileges needed):
  - **`AWDLMonitor`**: awdl0 and llw0 going up or down, the moment it happens (a `PF_ROUTE` routing socket),
    plus the bytes moved each second.
  - **`UsageTracker`**: whether AWDL is *in use*. The rule is data in at least 3 of the last 10 seconds, on awdl0
    or llw0 (Sidecar's video goes over `llw0`). Idle AWDL has data in only ~3% of seconds; AirDrop, Universal
    Control and Sidecar move data in most.
  - **`AWDLPolicy`**: the decisions, as plain logic with the time passed in. Two modes:
    - **smart:** off while needed. If macOS turns AWDL back on, it's left on while it's in use (an AirDrop
      transfer, Universal Control, Sidecar) and turned off 30 s after it stops (quiet spells inside one AirDrop can pass 10 s). If nothing uses it within 8 s, it
      goes off again. `pauseNow()` skips the wait while nothing uses it. Something that only keeps looking for a
      device (`busy: false`) is cut after 90 s, and AWDL is then kept off for 1, 2, then 5 minutes at a time whatever asks; `allow(now:)` ends that.
      As managing starts, only something `busy` keeps it on.
      With `keepsLinks` false, a Universal Control link is cut at once (an iPad nearby links by itself when it's unlocked).
    - **alwaysOff:** off while needed, whatever asks. `allow(now:)` hands it back to macOS for 5 minutes (a waiting
      AirDrop then goes through); `allowUntilInactive()` until `active` goes false. It also notices when something keeps asking.

    When it's no longer needed (or the mode goes to `leaveOn`), AWDL is restored to how it was.
  - **`AWDLHelperClient`**: registers the helper with `SMAppService`, talks to it over XPC, and re-registers it
    when its code signature changes. Before every registration it checks who signed the helper and your app
    (`AWDLHelperSignature`).
- **`awdl-helper`**, the root half: a launchd daemon of about 350 lines, plus about 450 it shares with the app side
  (`AWDLHelperProtocol`). It turns `awdl0` down or up (`/sbin/ifconfig`, fixed arguments) and reports its state.
  Nothing else.
- **`awdlctl`**, a command-line example and test bed: `status`, `monitor`, `register`, `down`, `up`,
  `run smart|always-off`.

## Requirements

- macOS 13 or later (`SMAppService`, and XPC code-signing requirements on the listener).
- Swift 5.10 or later: Xcode 15.3+, or the Command Line Tools.
- To ship to other Macs: an Apple Developer ID certificate (the requirement names your team), the hardened
  runtime and notarisation. Ad-hoc signing works on your own Mac only (see below).
- A Mac with Wi-Fi. Macs without `awdl0` are fine: the monitor reports `nil` and there's nothing to manage.

## Security model

- The helper runs as root, so it does as little as possible: two fixed commands, no arguments from the caller.
  All policy lives in the unprivileged app.
- It only accepts connections from code matching a **code-signing requirement**:
  `anchor apple generic and certificate leaf[subject.OU] = "<TEAM ID>" and identifier "<your app's bundle id>"`.
  That means your app, signed by your team.
- **How your app proves who it is:** nothing to code. The helper builds that requirement itself: the team from
  its own signature, the bundle id from the app it sits in (`<app>.app/Contents/MacOS/<helper>`). It doesn't trust
  the daemon's plist for it: the plist is sealed by your app's signature, which makes a change detectable, not
  impossible. A `--requirement` in the plist is only a cross-check; if it differs, the helper refuses to run. It
  also refuses to run when it's signed without a team (ad hoc), unless it was built for development (`DEBUG`, or
  `-Xswiftc -DAWDL_HELPER_DEVELOPMENT`). The helper sets the requirement on its XPC listener
  (`NSXPCListener.setConnectionCodeSigningRequirement`), so macOS checks every connecting process's signature
  before the helper sees it. There are no tokens or shared secrets. Your app connects with
  `NSXPCConnection(machServiceName:options: .privileged)`, which `AWDLHelperClient` does for you.
- **Who the app registers:** registering the daemon makes launchd run its file as root, and an app bundle is
  usually writable by its user, so another process running as that user could swap the helper. Give
  `AWDLHelperClient` a `signature` (`AWDLHelperSignature.sameCertificate(executable:identifier:)` for the usual
  case: the helper signed with your app's own certificate). Before every registration, and at launch while it's
  registered (`reregisterIfChanged`), it checks the helper file and the whole app bundle strictly with the
  Security framework (the bundle's seal covers the daemon's plist). If they don't pass it throws
  `AWDLHelperError.damaged`, and unregisters the helper if it's registered. Tell the user to reinstall, and don't
  call the helper. The requirement comes from your running app's own signature, so development and release
  builds both pass without a hash in your code. An app signed ad hoc has no certificate to compare, so it fails
  (`.adHoc`) unless you pass `allowAdHoc: true` (a test bed on one Mac).
- **What that check can't stop:** it narrows the gap, it doesn't close it. A process that can write to your app's
  bundle could still swap the helper file between the check and launchd starting it, and launchd would run that file
  as root.
- A caller that got past the client requirement could still only turn `awdl0` down or up.
- **Safety switch:** if a connection that turned AWDL off goes away (the app quit, crashed, or closed it), the
  helper turns AWDL back on. A crashed app never leaves AirDrop broken.
- The user approves the helper once in **System Settings › General › Login Items & Extensions**, and can switch it
  off there at any time.
- Each app bundles and signs **its own copy**. There's no shared system-wide helper for another app to talk to.

## Embedding it

1. Add the package and depend on `AWDLKit`. In Xcode: File › Add Package Dependencies, with the URL below. In a
   `Package.swift`:

   ```swift
   dependencies: [
       .package(url: "https://github.com/MajdiJ/lanscape-awdl-helper.git", from: "1.0.1"),
   ],
   targets: [
       .executableTarget(name: "YourApp", dependencies: [
           .product(name: "AWDLKit", package: "lanscape-awdl-helper"),
       ]),
   ]
   ```

2. Build the `awdl-helper` product (`swift build -c release --product awdl-helper` in a clone of this repo, at the
   same version) and put it in your app at `Contents/MacOS/awdl-helper`.
3. Add `Contents/Library/LaunchDaemons/<label>.plist`. [`scripts/make-test-app.sh`](scripts/make-test-app.sh)
   writes one, and the order of signing there is the reference:
   - sign the helper (with `--identifier <label>`)
   - read its team, then write the requirement into the plist (a cross-check: the helper builds the same one
     itself, and refuses to run if they differ)
   - sign the app last, which seals the plist and the helper inside it
4. In the app:

```swift
import AWDLKit

// The helper is signed with your app's certificate and `--identifier <label>` (step 3).
let label = "com.example.app.awdl-helper"
let helperFile = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/awdl-helper")
let helper = AWDLHelperClient(label: label, signature: .sameCertificate(executable: helperFile, identifier: label))
if helper.status != .enabled {
    // Throws AWDLHelperError.damaged if the helper or the app has been changed: tell the user to reinstall.
    if try helper.register() == .requiresApproval { AWDLHelperClient.openLoginItems() }
}

var policy = AWDLPolicy(mode: .smart)
let monitor = AWDLMonitor()
monitor.onUpdate = { snapshot, _ in
    policy.active = streaming   // whenever your app needs smooth Wi-Fi
    if let action = policy.update(now: Date(), awdlUp: snapshot.awdlUp == true, inUse: snapshot.inUse) {
        Task { try await helper.setAWDL(up: action == .up) }
    }
}
monitor.start()
```

5. **Register only from one place.** `AWDLHelperClient` does nothing unless the app is directly in
   `/Applications` (`AWDLInstallLocation`): no registering, no status query, no calls. macOS's background-items
   database ties the helper to your **bundle id**, not a path, so when copies at other paths (the DMG, Downloads,
   a translocated copy, development builds) register or query it, macOS can lose track of which copy owns it.
   launchd then can't find the helper ("The specified path is not a bundle") while `status` still says
   `.enabled`, and unregistering doesn't fix it (only `sfltool resetbtm` does). Offer to move the app to
   `/Applications` when it runs from anywhere else, and give development builds their own bundle id and label.
6. When your app quits or the Mac goes to sleep, call `policy.finish(awdlUp:)` and carry out the `.up` it returns
   (the helper's safety switch also covers a crash). To take the helper away, call `unregister()`.
7. At launch, call `reregisterIfChanged(helperExecutable:registeredID:)` with the id you stored last time. Otherwise
   launchd refuses to start a helper whose signature changed in an update ("spawn failed", `EX_CONFIG`). It
   waits for macOS, which refuses to register a helper again just after it was unregistered (`registerWhenReady`),
   and throws if it still can't: don't store an id then, and try again. It
   throws `.damaged` (and unregisters) when the registered helper no longer passes the signature check.

Ad-hoc signed builds have no team, so their requirement is the identifier alone, which anyone can copy. The
helper runs like that only when built for development, and `AWDLHelperClient` registers it only with
`allowAdHoc: true`. Use that for local development only. Shipping to other Macs needs a Developer ID certificate
and notarisation.

## Trying it

The checks are a small executable rather than XCTest or Swift Testing, so they run with the Command Line Tools
alone. `swift test` finds nothing; use:

```sh
swift build
swift run awdlkit-selftest                     # the policy, usage and signing checks (exits 1 on a failure)
swift run awdlctl monitor 60                   # watch awdl0/llw0, no helper needed
scripts/make-test-app.sh "Apple Development"   # build/AWDLCtl.app, signed
build/AWDLCtl.app/Contents/MacOS/awdlctl register   # then allow it in Login Items
build/AWDLCtl.app/Contents/MacOS/awdlctl run smart 120
build/AWDLCtl.app/Contents/MacOS/awdlctl unregister
```

`scripts/make-test-app.sh` takes a signing identity (or `-` for ad hoc, which builds the helper for development),
and `BUNDLE_ID` / `OUT` in the environment (default `com.example.awdlctl`, `build/`). The helper's label is
`<bundle id>.awdl-helper`. CI (`.github/workflows/ci.yml`) runs `swift build` and the checks on every push.

### awdlctl

Everything but `monitor` and `status`'s interface lines needs the helper, so run it from inside `AWDLCtl.app`
(SMAppService finds the daemon's plist in the bundle around it). Unlike a real app, awdlctl registers from
wherever it is: keep only one copy of `AWDLCtl.app`.

| Command | What it does |
|---|---|
| `status` | awdl0 / llw0 up or down, the helper's registration status and version |
| `register`, `unregister` | the daemon (the first time, allow it in Login Items) |
| `login-items` | opens System Settings › General › Login Items & Extensions |
| `monitor [seconds]` | up/down events and traffic, no helper needed (default an hour) |
| `down [seconds]` | AWDL off until the time is up or Ctrl-C; then it exits and the helper turns AWDL back on |
| `up` | AWDL on |
| `run smart\|always-off [seconds] [--allow-after N]` | the policy, active for that long (default 60 s), then restores; `--allow-after` calls `allow(now:)` after N seconds |

## Safety notes

- **What turning AWDL off breaks, while it's off:** AirDrop (other people's devices can't see the Mac; your own
  devices' transfers wait and finish once AWDL is allowed), Universal Control, Sidecar, AirPlay to nearby devices
  and similar features. `smart` lets them run while they're in use; tell your users what `alwaysOff` costs.
- **It always comes back:** when your app stops needing it, quits or crashes, when the helper's connection
  closes, and when launchd stops the helper (unregistered, or switched off in Login Items) while AWDL is off. If anything is ever left off, `sudo ifconfig awdl0 up` (or a restart) turns it back on.
- **Logs:** `log stream --predicate 'subsystem == "awdl-helper"'` shows every request, with the caller's pid.
- **Removing it:** `unregister()` (awdlctl: `unregister`), or switch it off in Login Items. If `status` says
  `.enabled` but the helper never answers, see step 5 of Embedding it; `sfltool dumpbtm` shows macOS's records.
- This project isn't affiliated with Apple. AWDL is undocumented, and a macOS update could change how it behaves.

## Prior art

Tools that turn AWDL off, some of which keep it off: [stop-stutter](https://github.com/burakgon/stop-stutter),
[ping-warden](https://github.com/oliverames/ping-warden), [AWDLControl](https://github.com/james-howard/AWDLControl),
[awdl-toggle](https://github.com/yay/awdl-toggle), [awdlkiller](https://github.com/jamestut/awdlkiller). This
project adds a "smart" mode (let AWDL run while it's in use) and a package other apps can embed.

## Reporting a security problem

See [SECURITY.md](SECURITY.md).

## Licence

MIT. See [LICENSE](LICENSE).
