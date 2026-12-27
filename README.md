# Picture Rail

A Home Assistant dashboard and photo frame for Nerves touch displays.

- Full-screen photos from your [Immich](https://immich.app) albums, with
  GPU crossfades. A rolling cache of the next photos (in memory, to
  spare the frame's storage) keeps the slideshow going when the network is
  down.
- Or photos from iCloud shared albums, given just the album's link.
- Or photos from Adobe Lightroom albums shared by link.
- Or photos sent straight from a phone: scan the frame's QR code, choose
  photos, and they're on the frame. No server needed.
- Tap the screen for an LCARS-style panel with every Home Assistant
  device, organised like Home Assistant's Overview dashboard: floors,
  areas, then lights, climate, media and the rest. Tap to toggle, long-press
  for details (brightness, setpoints, cover position, volume). The panel
  hides itself after a while and the slideshow resumes.
- In landscape, where you tap the photos matters: the bottom opens the
  panel, the left goes back a photo, the right shows the next one now, and
  the top holds the photo on screen ([Taps on the photos](#taps-on-the-photos)).
- The UI and photos rotate with the device when it has an orientation
  sensor.

It is built with [Emerge](https://hex.pm/packages/emerge) (Skia on the
GPU), [Solve](https://hex.pm/packages/solve) for state, and
[hassock](https://hex.pm/packages/hassock) for Home Assistant.

## Supported hardware

| Target | Device | Nerves system |
|---|---|---|
| `frame156` | Pastigio FRAME156 (Rockchip PX30, 1920x1080 touch) | [nerves_system_rk3326_frame156](https://github.com/bbangert/nerves_system_rk3326_frame156) |
| `pf1007l` | AEEZO PF1007L (Allwinner A33, 800x1280 touch) | [nerves_system_pf1007l](https://github.com/bbangert/nerves_pf1007l_pictureframe/tree/main/nerves_system_pf1007l) |
| host | your laptop (a window, for development) | - |

### Adding another touch display

Everything device-specific is behind `PictureRail.Hardware`
(`lib/picture_rail/hardware.ex`). To run Picture Rail on another Nerves device
with a touchscreen and a GPU (or enough CPU for raster rendering):

1. Add its Nerves system to `deps/0` in `mix.exs` and its target name to
   `@all_targets`.
2. Write `lib/picture_rail/hardware/<device>.ex` implementing the behaviour:
   `children/0` for any sensors or boot-time tweaks, `emerge_config/0` for
   the display output, renderer and input, and `screen_size/0` (DRM devices
   can use `PictureRail.Hardware.drm_screen_size/1`); see
   `PictureRail.Hardware.Frame156`, or `PictureRail.Hardware.PF1007L` for
   a screen that is mounted in portrait. If the device can sense its
   orientation, report changes with `PictureRail.Orientation.report/1`.
3. Add `config/<target>.exs` with
   `config :picture_rail, hardware: PictureRail.Hardware.<Device>, data_dir: "/root"`.

## Private installation and automatic updates

**Updates come from stable GitHub releases.**
Fresh installations only. Existing developer images need a private
reinstall. Before enabling a stable release for a device, require candidate
results on it, license and source clearance, demonstrated recovery and
explicit owner approval. [release/clearance.md](release/clearance.md)
records what was tried. See the [offline release procedure](release/README.md).

### Prepare on the owner's computer

1. Identify the board, panel and radio from local records. Match the exact
   paths in [hardware-v1.json](scripts/hardware-v1.json). Keep stock files,
   exports, build directories and private firmware out of Git and CI.
   FRAME156 needs its own resource DTB, touch firmware and radio files.
   A partition backup may omit userdata. The touch extractor expects
   `parts/p5-kernel.img.gz`. A chunked `chunks/*.img.zst` dump requires
   separate partition reconstruction using its own map. The kernel alone
   lacks the p4 resource. A hardware export cannot restore Android or photos.
2. Set the paths to the pinned system checkouts with
   `source scripts/ota-env.sh` and override either path as needed. FRAME156 also needs the
   reviewed baseline.json described in the release procedure. Example local builds follow.
   Replace the paths and choose only the matching hardware.

```sh
scripts/ota-build frame156 private --identity frame156/rk805/gsl3676/rk915 \
  --inputs "$HOME/owner/rk805" --export "$HOME/safe/rk805" \
  --baseline "$BASELINE" --output "$HOME/private/rk805"
scripts/ota-build pf1007l private --identity pf1007l/pf1007l/15x10/aic8800dc-h-u02 \
  --inputs "$HOME/owner/pf" --export "$HOME/safe/pf" \
  --output "$HOME/private/pf"
```

For RK809 change both the identity and directories to RK809. PF 13×10
remains unqualified. Export uses a new directory under an existing parent.
You may substitute `--skip-export`. Losing the files may then prevent
reinstallation. Input verification always runs. OTA requires no export receipt.

3. The build copies `picture_rail.fw` and `provenance.json` into the
   `--output` directory and removes its work folder, which holds tens of
   gigabytes; a failed build removes it too. `--keep-work` keeps the folder
   in place of `--output`, for the release procedure; a GitHub Actions
   runner keeps it without being told. Keep the firmware
   private and check it with `fwup -V -i picture_rail.fw` before use.
   Erasure requires separate authorization. Follow the linked system README
   for RockUSB or PF rescue SD. First setup consumes a one-time marker,
   prepares shared storage, verifies the files and restarts. Check touch,
   Wi-Fi and local access before depending on the device. Developer SSH
   keys are excluded. The frame makes its own key: see
   [SSH access](#ssh-access).

### Updates and recovery

After startup and clock synchronization, the device checks stable GitHub
releases automatically, then roughly daily with jitter. Failures back off.
A compatible newer release stages on the inactive slot. A failed
trial is quarantined. Wait for a corrected higher version.
For a stalled update check time, writable storage, touch and radio, the
running version, target and FRAME156 baseline against the release's files.
A missing target can skip a release.

Updates are not signed. The frame trusts whatever a stable release of this
repository carries, so anyone able to publish a release here can install
firmware on it. Protect the GitHub account and its release permissions.

Keep a private installer offline. A/B cannot repair shared storage,
a torn partition table or unreadable boot metadata. Reinstall via RockUSB
for FRAME156 recovery or kernel/module changes. PF can update the kernel
with its slot. Rebuild a rescue SD for PF recovery and use it to reinstall
eMMC if needed. Bootloader changes require a separate local procedure.

### SSH access

Every build runs an SSH server. On its first start the frame makes its own
key and keeps it on its storage, so it is the same after a restart or an
update. For the first 15 minutes after the frame starts, anyone on the
network can fetch the private key from the settings page's address. After
that it isn't served again until the frame restarts.

```sh
curl -o picture_rail_ssh_key http://<frame>/ssh-key
chmod 600 picture_rail_ssh_key
ssh -i picture_rail_ssh_key root@<frame>
```

That is an IEx shell, with SFTP for files. The key is not paired or
password protected: fetch it on a network you trust, and keep the file
private. Each fetch is logged with the address it came from.

To install a firmware file from your computer on a frame that was set up
with a private installer (developer builds take `mix upload`):

```sh
scripts/push-firmware <frame> picture_rail.fw picture_rail_ssh_key
```

The frame checks the file as it checks an update (this frame's target and,
on a FRAME156, its kernel baseline), writes it to the slot it isn't
running and restarts into it. Firmware that doesn't come up is replaced by
the old on the next restart. Unlike an update, any version may be sent,
an older one included. The next automatic update still moves the frame to
the newest release. The script waits for the frame to come back and
validate the new firmware, and fails if the trial does. `mix upload` and `ssh -s fwup` work on developer
builds only.

## Developer builds

The following overlay and firmware upload instructions apply only to local
developer images. Keep these images out of the release process.

You need the host tools in `mise.toml` (the host's major OTP must match
the target system's) and the Nerves bootstrap archive
(`mix archive.install hex nerves_bootstrap`).

```sh
mix deps.get
mix test                  # host tests
mix run --no-halt         # run on the host in a window (needs settings, below)

export MIX_TARGET=frame156
mix deps.get
mix firmware
```

The FRAME156 system is used from a local checkout until it publishes
release artifacts: by default `../nerves_system_rk3326_frame156`, or set
`FRAME156_SYSTEM_PATH`. The PF1007L's is used the same way, from
`../nerves_pf1007l_pictureframe/nerves_system_pf1007l` or
`PF1007L_SYSTEM_PATH`.

### SSH keys

A developer build authorizes your `~/.ssh/id_*.pub` keys and any `*.pub` in
this project's `.ssh/` directory (git-ignored), as well as the frame's own
key ([SSH access](#ssh-access)). To make a key just for the
device:

```sh
ssh-keygen -t ed25519 -N '' -f .ssh/picture_rail_ed25519
```

### FRAME156 touchscreen firmware

The GSL3676 touch controller needs a firmware blob that can't be
redistributed. If you build the system yourself with the blob in its
`rootfs_overlay/lib/firmware/silead/`, it's already in the image.
Otherwise (a system release artifact can't include it), extract it from
your own frame's stock kernel with the system repo's script and put it in
this project (the path is git-ignored):

```sh
../nerves_system_rk3326_frame156/scripts/extract-touch-fw.py \
  <backup>/parts/p5-kernel.img.gz \
  rootfs_overlay/lib/firmware/silead/gsl3676.fw
```

The FRAME156 with an RK805 board uses another blob, saved as
`gsl3676-rk805.fw`; the system README has the command. With both files in
place, one firmware runs on either board.

The backup has to be taken while the frame still runs Android: installing
Nerves overwrites the stock kernel. The system README's
[Touchscreen](https://github.com/bbangert/nerves_system_rk3326_frame156#touchscreen)
section has every step, from the backup to checking `silead_ts` on the
frame.

### PF1007L: installing on a microSD card

The PF1007L starts from its microSD slot when there's a bootable card in
it, and from its internal storage (Android) when there isn't, so nothing
on the frame is overwritten: take the card out to have the stock frame
back. Build the firmware, then write the whole card, which erases it:

```sh
export MIX_TARGET=pf1007l
mix deps.get
mix firmware
mix burn            # or: mix firmware.image picture_rail.img, and write that
```

With a USB cable to a computer the frame also shows up as a network
adapter, which is a way in (`ssh nerves.local`) before Wi-Fi is set up.

### Installing

Upload new firmware over SSH. The device tries it once: it's marked good
once the viewport has been up for 30 seconds (`PictureRail.FirmwareGuard`),
and if that hasn't happened within 3 minutes, or the device restarts
before then, it falls back to the previous firmware:

```sh
ssh -i .ssh/picture_rail_ed25519 -s <device-ip> fwup < _build/frame156_dev/nerves/images/picture_rail.fw
```

## Setting up

Everything can be set up on the frame. Editing the settings file
([Settings](#settings)) still works too.

On first boot (no Wi-Fi saved, no Ethernet and nothing set up), the frame
opens Setup on its Wi-Fi page a few seconds after it starts. Any other
time, tap the screen (in landscape, the bottom of it:
[Taps on the photos](#taps-on-the-photos)) and choose **Setup**, the last
item in the panel's navigation. Setup has four sections:

- **Wi-Fi**: choose a network (or OTHER NETWORK... for a hidden one), type
  the password on the on-screen keyboard and tap JOIN. The frame tries the
  network for up to 30 seconds and saves it only once it has an address.
  A wrong password, or a network out of reach, puts the previous one back.
- **Photos**: the photo sources, a pill for each, saying whether it's
  on. Each has its own settings and a switch to show its photos; the
  frame mixes the photos of every source that is turned on, and one
  turned off keeps its settings. For Immich, the settings are the
  server URL and the API key, then LOAD lists your albums to choose from.
  TEST checks the connection without saving. For iCloud, it's a list
  of shared albums, each with a name, its link and a switch of its own
  ([iCloud shared albums](#icloud-shared-albums)); the link is easiest to
  paste [from a phone](#from-a-phone-or-laptop). Lightroom has the same
  list, of its own links ([Lightroom shared albums](#lightroom-shared-albums)). Uploads has nothing to set up: turn it on, save, and add photos from a phone
  ([Uploading photos](#uploading-photos)).
- **Home Assistant**: the URL and a long-lived access token.
- **Slideshow & panel**: the photo interval and fade, whether to show
  [only photos that fit, or zoom them](#avoiding-black-bars), how many photos
  are kept ready, Live Photos, and the panel's timings.

Changes are kept as a draft until SAVE, which checks them as the settings
file is checked. DISCARD drops the draft.

### From a phone or laptop

Keys and tokens are long to type on the frame, so the frame also serves a
settings page on your network (port 80, or 4080 on the host):
`http://<hostname>.local`, advertised over mDNS. While the frame is
connected, Setup shows a QR code, the address and an 8-digit code beside
its sections.

- Scanning the QR code opens the page with the code filled in: tap Pair.
- In any other browser, open the address and type the code.

Each code pairs one device and then changes; it also changes by itself
every 30 minutes, and five wrong tries change it and lock pairing for a
minute (doubling each time, up to an hour; an hour without wrong tries
starts it over). A paired browser stays paired for 12 hours. FORGET
DEVICES on the frame logs every paired browser out and lifts a lockout.
The page only answers to the frame's own name or an IP address, and
refuses posts from other sites.

The page has the same sections as the frame, apart from Wi-Fi (changing it
from the network you're on would cut the page off). Keys and tokens are
never shown back: leave the field empty to keep the saved one. Changing a
server's address (or turning off its certificate check) needs its key or
token entered again, so a saved one is only ever sent to the server it was
saved for. Albums are
listed from the saved connection, so on a new frame save the URL and key
first. The page is plain HTTP on your local network, like the Home
Assistant connection can be: pair only on a network you trust.

### Uploading photos

With **Uploads** turned on, the frame shows the photos you send it from
the settings page. Pair a phone, tablet or laptop as above,
open **Uploaded photos**, choose photos and tap Send.

Each photo is resized in the browser to the frame's screen before it's
sent, so a camera original becomes a few hundred kilobytes, turned the
right way up, without its location or other metadata. The frame keeps
JPEGs and PNGs, up to 1000 of them, under `uploads/` in its data
directory (`/root/uploads` on a device), and the same photo sent twice is
kept once. The page lists what's on the frame, with a Remove button for
each.

A new photo is shown after the one the frame already has ready. Otherwise
the slideshow goes through every photo once, in a shuffled order, before
any comes round again. Photos can be uploaded while Uploads is turned
off; they're shown once it's on. A Live Photo arrives as a still.

Anyone you pair can also change the frame's settings: pairing is for
people you'd hand the frame to.

## Taps on the photos

With the frame in landscape, the screen is divided in four by its two
diagonals, and a tap on the photos does what its part is for:

| Where | What a tap does |
|---|---|
| Left | Goes back one photo, up to three. The older photo stays for the usual time, then new photos carry on |
| Right | Shows the next new photo now, also after going back |
| Top | Holds the photo on screen. A pause symbol shows in the top right corner until the next tap, anywhere, lets it go |
| Bottom | Opens the panel |

A symbol in the top right corner also shows for a moment when there's no
older photo to go back to, and while the next photo isn't ready yet: it's
shown as soon as it is.

The last three photos are kept in memory with the one on screen, so going
back works at once and without the network. Changing the photo sources
empties that history.

With the frame in portrait, and before the first photo, a tap anywhere
opens the panel.

## Settings

Settings live in a JSON file in the data directory: `/root/picture_rail.json`
on the device (`tmp/data/picture_rail.json` on the host). There's none until
something is set up. You can also edit it over SSH; Picture Rail notices
changes within ten seconds, or run `PictureRail.Settings.reload()` in the
device's IEx shell to see any validation errors straight away. An invalid
file is logged and the previous settings stay in use.

```json
{
  "photo_sources": {
    "immich": {
      "enabled": true,
      "url": "https://photos.example.com",
      "api_key": "...",
      "album_ids": ["8b0c...", "1f2e..."]
    },
    "uploads": {"enabled": false}
  },
  "home_assistant": {
    "url": "http://homeassistant.local:8123",
    "token": "..."
  },
  "screen": {"brightness": 80, "auto_brightness": true},
  "slideshow": {"interval_ms": 6000, "fade_ms": 1500, "fitting_only": false, "zoom": false,
                "blur": false, "smart_crop": true},
  "cache": {"window": 25, "include_live_photos": true},
  "panel": {"timeout_ms": 30000, "long_press_ms": 500},
  "live_photo": {"pause_ms": 3000}
}
```

`photo_sources` has a section for each photo source that is set up. The
frame shows the photos of every one whose `"enabled"` is `true` (the
default), mixed: each photo is as likely to come next as any other,
whichever source it's from. Turn a source off and its settings are kept.
Immich, iCloud and Lightroom photos are downloaded into memory, which
those that are on share by how many photos each has: a library of
thousands beside an album of a dozen gets most of it, and no source gets
less than 4 MB. The shares are even when the frame starts, and follow the
counts within a minute or so of the sources having listed their photos.

Files from earlier versions have one source, as `"photo_source"` with a
`"type"`, or an `"immich"` section. They still work, and move into
`"photo_sources"` the next time the frame saves the settings.

Only the credentials are required; everything else has the defaults
shown. Leave a section out when that service isn't used. Picture Rail keeps
the file readable only by its owner (mode 0600).

For uploaded photos the section is just `"uploads": {}`, and for iCloud
shared albums
`"icloud": {"albums": [{"name": "Summer", "link":
"https://photos.icloud.com/shared/album/...", "enabled": true}]}`. Only
the link is required: an album without a name is called "Album 1",
"Album 2" and so on, and it's shown unless `"enabled"` is `false`. A file
from an earlier version has `"links"` instead, a list of the links alone:
each is read as such an album, and the frame writes them as `"albums"`
the next time the albums are changed.

Lightroom shared albums are the same list under `"lightroom"`, with
Lightroom's links: `"lightroom": {"albums": [{"name": "Summer", "link":
"https://adobe.ly/...", "enabled": true}]}`.

`home_assistant.ssl_verify` (default `true`) can be set to `false` for a
self-signed certificate on an `https://` URL.

### Brightness

On frames whose backlight can be set (the PF1007L and the FRAME156),
`screen.brightness` is the brightness in percent in a well-lit room. With
`screen.auto_brightness` on ("Dim with the room") a frame with a light
sensor (the PF1007L) follows it, down to 5% in the dark.

### Display hours

With `screen.schedule` on ("Off outside display hours"), the backlight is
off except from `screen.on_at` to `screen.off_at` (`"07:00"` and
`"22:00"` unless set; 24 hours, and a day may end after midnight). The
times are those of `screen.time_zone`, an IANA name such as
`"America/Los_Angeles"`, which has to be set: the frame's own clock runs
in UTC. Daylight saving time is followed.

A touch lights the screen for a minute after the last one, so the panel
can be used at night. The touch that lights it does nothing else: it
doesn't open the panel or change the photo, and the next one does. The
slideshow carries on behind the dark screen.

### Avoiding black bars

Photos are shown whole, so a portrait photo on a landscape screen has
large black bars beside it. With `slideshow.fitting_only` set to `true`
("Only photos that fit"), the frame skips photos that would cover less
than 70% of the screen. In landscape it shows the usual landscape photos
(4:3, 3:2, 16:9), and leaves out portrait ones, squares and wide
panoramas; stand the frame upright and it's the other way round. If none
of the photos fits, it shows them all.

With `slideshow.zoom` ("Zoom to fill") there are no bars at all: each
photo fills the screen, and what sticks out is cut off. On its own that
cuts a lot off a portrait photo on a landscape screen (over half of it).
With both settings on, a photo loses at most 30%, and usual ones much
less.

`slideshow.blur` ("Blurred edges") is the way between: a photo is enlarged
until it fills the screen or has lost a fifth, and what's left of the
screen shows a dark, blurred copy of it. On a 16:10 screen the usual
shapes (4:3, 3:2, 16:9) fill it; squares and photos of the other
orientation get blurred edges. With `slideshow.zoom` on as well, photos
fill the screen.

With `slideshow.smart_crop` ("Smart crop", on unless you turn it off),
what's cut off isn't simply the same on both sides. People's faces stay in
view, the larger ones first, and otherwise the part that looks best does.
Two small neural networks work that out on the frame, from a small copy of
the photo:

- [YuNet](https://huggingface.co/opencv/face_detection_yunet) finds faces.
  It doesn't tell whose they are.
- [GAIC](https://github.com/HuiZeng/Grid-Anchor-based-Image-Cropping-Pytorch)
  says how good a crop looks. It learned that from people's scores for
  about 90 crops of each of a few thousand photos.

Both are under the MIT license (`priv/yunet`, `priv/gaic`). On the PF1007L
they take about two seconds, while the photo before is on screen, and once
for each photo until the frame reboots: the result is kept in memory. The C programs that
run them (`c_src/`) are built along with the app, so the host needs `make`
and a C compiler.

### Adding a photo source

A photo source is a module implementing the `PictureRail.PhotoSource`
behaviour (`PictureRail.Immich.Source` is the example with a server
behind it, `PictureRail.Uploads.Source` the one with nothing to set up, and
`PictureRail.ICloud.Source` and `PictureRail.Lightroom.Source` two that
reuse Immich's photo cache):

- `type/0` is the name of its section in `photo_sources`, and `label/0`
  its name on the Setup page.
- `fields/0` declares its settings as `PictureRail.Setup.Field`s (URL,
  text, secret, toggle, integer, seconds, or choices). The settings file
  is validated against them, and the frame's Setup page and the web page
  draw their forms from them, so the source needs no UI code.
  `validate/1` adds any checks across fields.
- `choices/2` lists the choices for a `{:choices, :multi}` field (Immich's
  albums) and `check/1` tests a connection. Both may be slow: they run in a
  task.
- `child_spec/1` starts its process, which fetches and caches photos;
  `next/3` and `stats/1` answer the slideshow and the UI without waiting
  on the network. It runs while the source is turned on, beside the others.
- `cached?/0` (optional) says it keeps downloaded photos in memory, under
  `PictureRail.Paths.photo_cache_dir/1`. Those sources share the room:
  each starts with the `:share` given to `child_spec/1`, and `limit/2`
  (optional) tells it a new limit while it runs, as the sources' photo
  counts become known.
- `discard/0` (optional) deletes what the source kept, once it is turned
  off and stopped, so the others get the room.

Then list it, with the sources you keep:

```elixir
config :picture_rail,
  photo_sources: [
    PictureRail.Immich.Source,
    PictureRail.ICloud.Source,
    PictureRail.Lightroom.Source,
    PictureRail.Uploads.Source,
    MySource
  ]
```

### iCloud shared albums

In Photos on iOS 27 or later, share the album, let **Anyone with the
Link** open it, and copy the link. It looks like
`https://photos.icloud.com/shared/album/...`. The frame needs no Apple
Account; it checks for new and removed photos every ten minutes, and
whenever the frame is turned.

The albums are a list, on the frame and on the [settings
page](#from-a-phone-or-laptop). Each has a name and a switch: the frame
shows the photos of the albums that are turned on, and one turned off
keeps its link. ADD ALBUM LINK opens a screen for a new album's name and
its link; EDIT opens the same for one there is, where it can also be
removed. Without a name an album is called "Album 1", "Album 2" and so
on. On the frame, SAVE keeps the changes. On the settings page the
switches are saved with Save, and an album's own page saves that album
as soon as you add, change or remove it.

- Anyone who has the link can see the album, and Apple also gives them
  the owner's name and Apple Account email address. Treat the link like a
  password. The frame keeps it in its settings and out of its log.
- The frame shows the 2048-pixel JPEG iCloud makes of each photo. iCloud
  makes none for a photo smaller than that: if it isn't a JPEG or PNG
  itself (a cropped HEIC, say), the frame only gets its thumbnail, which
  looks soft.
- Videos are left out, and Live Photos are stills.
- Links to the older public websites
  (`www.icloud.com/sharedalbum/#...`) don't work.
- Apple has no documented way to read these albums. The frame does what
  the album's web page does, so a change there can break it until Picture
  Rail is updated. The photos already on the frame keep showing.

### Lightroom shared albums

In Lightroom, share the album, let **Anyone can view** it, and copy the
link. The frame takes the short link the Share button gives
(`https://adobe.ly/...`) and the long one a browser ends up at
(`https://lightroom.adobe.com/shares/...`). Photos picked and shared
without an album work the same way: Adobe keeps them as an album of their
own. The frame needs no Adobe account.

The albums are a list with names and switches, as for
[iCloud](#icloud-shared-albums), on the frame and on the [settings
page](#from-a-phone-or-laptop).

- Anyone who has the link can see the album. Treat it like a password. The
  frame keeps it in its settings and out of its log.
- The frame shows the JPEG Adobe makes of each photo, raw files included:
  1280 pixels on the long side for a screen no larger than that, 2048 for
  a larger one. A smaller photo comes at its own size.
- Photos added to an album are noticed within ten minutes, or when the
  frame is turned. A photo edited in Lightroom shows as edited within a
  day: the frame lists every album again once a day, and when it starts.
- A short link is kept as you gave it, and the frame asks Adobe where it
  leads when it needs to. So a short link and a long one to the same album
  are both taken; its photos are shown once.
- An album whose link stops working is left out, and the others keep
  showing.
- Videos are left out. Albums shared by invitation only don't work.
- Adobe has no documented way to read these albums signed out. The frame
  does what the share's web page does, so a change there can break it
  until Picture Rail is updated. The photos already on the frame keep
  showing.

### Immich API key

Create an API key in Immich (Account settings, API keys) with these
permissions:

- `album.read` - list albums and notice changes
- `asset.read` - list the photos in the selected albums
- `asset.view` - download previews and Live Photo clips

Picture Rail downloads Immich's preview images (1440 px JPEG by default), not
the originals, so it doesn't need `asset.download`. If the server's
preview format is set to WebP, previews are skipped with a warning; switch
it back to JPEG in Immich's image settings.

Album ids are the last part of an album's URL in the Immich web app.

### Home Assistant token

Create a long-lived access token in Home Assistant (your profile,
Security, Long-lived access tokens). The panel shows every device the
token's user can see.

With an `https://` URL the certificate is verified against the system CA
store. Nerves systems usually don't have one, in which case hassock logs
a warning and connects without verification. Plain `http://` on your
local network sends the token unencrypted. On Nerves, `.local` names need
mDNS name resolution set up; an IP address or a regular DNS name always
works.

## Fonts

Antonio and Noto Sans, both under the SIL Open Font License; see
`priv/fonts/README.md`. "LCARS-style" describes the look only; Picture Rail
ships no Star Trek assets.

## License

Picture Rail is licensed under the Apache License 2.0; see [LICENSE](LICENSE).
The fonts and model weights under `priv/` keep their own licences, which sit
beside them. Firmware releases also contain third-party software; each
release lists it in `NOTICE.txt` and carries the matching source bundle.
