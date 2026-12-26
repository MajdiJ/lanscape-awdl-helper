# Security

`awdl-helper` runs as root, so security problems in it matter. Please report them privately.

## Reporting

Either:

- use GitHub's private reporting: [Report a vulnerability](https://github.com/MajdiJ/lanscape-awdl-helper/security/advisories/new)
  (needs a GitHub account), or
- email **contact@majdij.com** with "lanscape-awdl-helper security" in the subject.

Say what you found, how to reproduce it, and which version or commit. Please don't open a public issue for it.

You'll get a reply within a week. Once it's fixed, the release notes say what it was, and credit you if you'd
like.

## In scope

- **The root helper** (`Sources/awdl-helper`): anything that lets a process other than the app it belongs to
  call it, makes it do more than turn `awdl0` down or up, or leaves AWDL off when it should be back on.
- **The requirement checks** on both sides: the helper's client requirement (`AWDLRequirement`), and the app's
  check of the helper before registering it (`AWDLHelperSignature`).
- **`AWDLHelperClient`**: registering, re-registering or unregistering the helper in a way that runs code that
  isn't the app's own helper as root.
- `make-test-app.sh` and the embedding steps in the README, if following them leaves an app open to the above.

## Out of scope

- Attacks that already need root.
- AWDL itself, and what macOS does with it (report those to Apple).
- Ad-hoc and development builds (`allowAdHoc`, `AWDL_HELPER_DEVELOPMENT`): they're documented as safe on your
  own Mac only.
- Bugs in an app that embeds AWDLKit (report those to that app).

## Supported versions

The latest release. Fixes aren't backported.
