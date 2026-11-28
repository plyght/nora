# Updates

## Nora itself

Nora is sideloaded, so it updates itself through GitHub Releases:

- Pushing a tag like `v0.2.0` makes CI build the IPA, attach `Nora.ipa` and `source.json` to a GitHub Release, and stamp the version.
- **SideStore or AltStore:** add the source
  `https://github.com/plyght/nora/releases/latest/download/source.json` once. Updates then show up there and install in one tap.
- **In the app:** Ring settings → Software checks GitHub at most once a day. When a newer version exists, it shows the release notes and an "Update in SideStore" button.

## Ring firmware: read-only, on purpose

Nora shows the ring's firmware version, but it does not install firmware. The reasons:

- **Login:** official images come from Oura's private API and need your Oura account login.
- **Encryption:** the images are encrypted per device, and the ring verifies them itself.
- **Untested:** the ring's update protocol is documented by open_oura, but nobody has run it end to end.
- **No resume:** there is no documented way to resume an interrupted update. A failed flash could leave the ring needing Oura support.

Until a full update has been verified on every ring model, including what happens when one is interrupted, Nora tells you to update through the official app instead. Nora will never host or redistribute firmware images.
