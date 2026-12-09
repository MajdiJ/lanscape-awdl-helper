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
      transfer, Universal Control, Sidecar) and turned off 30 s after it stops (quiet spells inside one AirDrop can pass 10 s). If nothing uses it within 15 s, it
      goes off again. `pauseNow()` skips the wait while nothing uses it.
    - **alwaysOff:** off while needed, whatever asks. `allow(now:)` hands it back to macOS for 5 minutes (a waiting
      AirDrop then goes through); `allowUntilInactive()` until `active` goes false. It also notices when something keeps asking.

    When it's no longer needed (or the mode goes to `leaveOn`), AWDL is restored to how it was.
  - **`AWDLHelperClient`**: registers the helper with `SMAppService`, talks to it over XPC, and re-registers it
    when its code signature changes.
- **`awdl-helper`**, the root half: a launchd daemon of about 150 lines. It turns `awdl0` down or up
  (`/sbin/ifconfig`, fixed arguments) and reports its state. Nothing else.
- **`awdlctl`**, a command-line example and test bed: `status`, `monitor`, `register`, `down`, `up`,
  `run smart|always-off`.

## Security model

- The helper runs as root, so it does as little as possible: two fixed commands, no arguments from the caller.
  All policy lives in the unprivileged app.
- It only accepts connections from code matching a **code-signing requirement**:
  `anchor apple generic and certificate leaf[subject.OU] = "<TEAM ID>" and identifier "<your app's bundle id>"`.
  That means your app, signed by your team. It refuses to start without a requirement.
- **Safety switch:** if a connection that turned AWDL off goes away (the app quit, crashed, or closed it), the
  helper turns AWDL back on. A crashed app never leaves AirDrop broken.
- The user approves the helper once in **System Settings › General › Login Items & Extensions**, and can switch it
  off there at any time.
- Each app bundles and signs **its own copy**. There's no shared system-wide helper for another app to talk to.

## Embedding it

1. Add the package and depend on `AWDLKit`.
2. Build the `awdl-helper` product and put it in your app at `Contents/MacOS/awdl-helper`.
3. Add `Contents/Library/LaunchDaemons/<label>.plist`. [`scripts/make-test-app.sh`](scripts/make-test-app.sh)
   writes one, and the order of signing there is the reference:
   - sign the helper (with `--identifier <label>`)
   - read its team, then write the requirement into the plist
   - sign the app last, which seals the plist and the helper inside it
4. In the app:

```swift
import AWDLKit

let helper = AWDLHelperClient(label: "com.example.app.awdl-helper")
if helper.status != .enabled {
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
6. At launch, call `reregisterIfChanged(helperExecutable:registeredID:)` with the id you stored last time. Otherwise
   launchd refuses to start a helper whose signature changed in an update ("spawn failed", `EX_CONFIG`).

Ad-hoc signed builds have no team, so their requirement is the identifier alone, which anyone can copy. Use that
for local development only. Shipping to other Macs needs a Developer ID certificate and notarisation.

## Trying it

```sh
swift run awdlkit-selftest                     # the policy and usage checks
swift run awdlctl monitor 60                   # watch awdl0/llw0, no helper needed
scripts/make-test-app.sh "Apple Development"   # build/AWDLCtl.app, signed
build/AWDLCtl.app/Contents/MacOS/awdlctl register   # then allow it in Login Items
build/AWDLCtl.app/Contents/MacOS/awdlctl run smart 120
build/AWDLCtl.app/Contents/MacOS/awdlctl unregister
```

## Prior art

Tools that turn AWDL off, some of which keep it off: [stop-stutter](https://github.com/burakgon/stop-stutter),
[ping-warden](https://github.com/oliverames/ping-warden), [AWDLControl](https://github.com/james-howard/AWDLControl),
[awdl-toggle](https://github.com/yay/awdl-toggle), [awdlkiller](https://github.com/jamestut/awdlkiller). This
project adds a "smart" mode (let AWDL run while it's in use) and a package other apps can embed.

## Licence

MIT. See [LICENSE](LICENSE).
