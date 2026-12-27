# Distribution clearance

FRAME156 is cleared for public distribution from version 0.1.1 and PF1007L
from version 0.1.2, by the owner's approvals of 2026-12-21 and 2026-12-22.
`scripts/source-pins.json` holds nothing. The engineering review of
2026-12-21 is below.

This is an engineering record, not legal advice.

## Decided by the owner, 2026-12-21

| # | What | Decision |
| --- | --- | --- |
| 1 | The FRAME156 device trees (`dts/` in the system) were written from the stock Android device tree. They carry a `GPL-2.0+ OR MIT` header. The Rockchip reference tree they trace to has the same terms, but no vendor source or grant covers the stock tree itself. | The owner accepts the risk. The `frame156` entry is removed from `holds` in `scripts/source-pins.json`. |
| 2 | Vendor files are already public in the system repositories, apart from anything Picture Rail releases. See below. | The owner leaves them as they are. Nothing was changed or withdrawn. |

The owner also decided that the first release is version 0.1.1, and that no
draft or stable release is made until hardware qualification is complete.
After the RK809 trials below the owner approved publishing 0.1.1 for FRAME156.

### Vendor files already public

- `bbangert/nerves_system_rk3326_frame156` tracks `board/rk-kernel.dtb` and
  `board/rk-kernel-rk805.dtb`, the two stock device trees. They are in the
  history and in every automatic tag archive.
- Its release `v0.1.0` (published 2026-10-20) carries
  `nerves_system_rk3326_frame156-portable-0.1.0-4193094.tar.gz`. That file
  contains `boot-a.img`, `boot-b.img` and `boot-resource.img`, built around
  the stock device tree, and `lib/firmware/rockchip/rk915_fw.bin` and
  `rk915_patch.bin`. A draft `v0.2.0` also exists.
- `bbangert/nerves_pf1007l_pictureframe` tracks
  `nerves_system_pf1007l/rootfs_overlay/lib/firmware/silead/gsl1680-pf1007l-13x10.fw`
  and `-15x10.fw`, the stock touch firmware.
- Outside the release profile, both radio packages install firmware from
  their upstream archives.

Picture Rail's own tracked tree has none of these. The only binary files it
tracks are the two model weight files and four fonts, all cleared below.

## Hardware qualification, 2026-12-21

One FRAME156 with the RK809 power chip was erased, installed from the
private installer and tried. Each result was read from the frame.

| Trial | Result |
| --- | --- |
| Cold install over USB, twice | Booted, ran first setup and joined Wi-Fi by touch both times. The second install used the installer with the console fix below. |
| Owner access and settings | SSH with the frame's own key. The saved settings were restored and the photo source came back online. |
| Update a→b→a→b, pushed over SSH | Every trial was validated and accepted. The uploaded file was gone afterwards. |
| Boot with no USB host | Early builds hung, because two checks before start wrote to a console that is a USB serial port. Fixed in 0.1.1. Restarts and one pushed update then passed with the cable removed. |
| Power removed during a hung trial boot | The frame came back on its earlier firmware and recorded the trial as failed. |
| Forced bad trial, no cable | The frame went back to its earlier firmware by itself and recorded the trial as failed. |

After 0.1.1 was published, the same day:

| Trial | Result |
| --- | --- |
| Update from the GitHub release, RK809 | The frame was restarted on 0.1.0. It took 0.1.1 by itself, validated it and recorded the trial as accepted. |
| Cold install over USB, RK805, two frames | Both were identified as RK805 before the erase, installed and joined Wi-Fi by touch. |
| Update from the GitHub release, RK805, two frames | Each took 0.1.1 by itself within minutes of joining Wi-Fi, validated it and recorded the trial as accepted. Saved settings were restored afterwards. |
| Boot with no USB host, RK805, one frame | The frame restarted when its USB cable was pulled, which the owner has seen on this board before. It came back on 0.1.1 with no cable. |

Not tried: a first-setup boot with no USB host, power loss while a slot is
being written, a boot with no network, a skipped release, and a forced bad
trial on RK805.

## PF1007L qualification, 2026-12-22

One PF1007L with the 15×10 touch panel was tried: first from a rescue
microSD card, then installed on its internal storage. Each result was read
from the frame.

| Trial | Result |
| --- | --- |
| First setup from the rescue card | Completed, and the panel was detected as 15×10. The first build had no Wi-Fi: the release profile's radio check also required chip revision U02, and this radio reports revision 7. The check no longer tests the revision, and logs what it saw. With the corrected build Wi-Fi came up. |
| Update pushed over SSH, on the card | Restarted into the other slot, validated and was recorded as accepted. The uploaded file was gone afterwards. |
| Forced bad trial, on the card | The frame went back to its earlier firmware by itself and recorded the trial as failed. |
| Install on internal storage | `pf1007l-emmc-install` checked the storage's CID, wrote and verified. The frame then started with no card, on Wi-Fi. The saved settings were restored and the photo source came back online. |
| Boot with no USB host | Every restart above ran with no USB cable. |

After 0.1.2 was published, the same day, on both targets:

| Trial | Result |
| --- | --- |
| Update from the GitHub release, PF1007L | The frame was told to check at once, not left to its daily timer. It took 0.1.2, restarted into the other slot, validated it and recorded the trial as accepted. Its settings file was unchanged and it was back on Wi-Fi. |
| Update from the GitHub release, FRAME156 RK809 | The same, from 0.1.1 to 0.1.2. |

The two RK805 frames were off the network and were not checked.

Not tried on PF1007L: power loss during an update, a boot with no network,
a skipped release, the 13×10 panel, and a radio other than the one above.

## 0.1.3, 2026-12-26

0.1.3 changes the settings file: `photo_source` became `photo_sources`, one
entry for each source with its own switch, and the iCloud `links` became
named `albums`. An older file is read as it is. The first save of any
setting moves the photo source into `photo_sources`; the iCloud `links` are
written as `albums` only when the albums themselves are changed, and until
then stay in the file as they were. Before the release the owner tried the
new Setup screens by touch on the FRAME156 RK809 frame, with a build made
before the last review fixes went in.

After 0.1.3 was published, each frame that was on the network was told to
check at once:

| Trial | Result |
| --- | --- |
| Update from the GitHub release, FRAME156 RK809 | It took 0.1.3, restarted into the other slot, validated it and recorded the trial as accepted. Its settings file was already in the new form, saved by the owner earlier that day. Immich was back online, and iCloud, turned on with its one album off, said so. |
| Update from the GitHub release, PF1007L | The same, from 0.1.2. Its settings file was still in the older form and was left as it was. Immich was back online. |

The two RK805 frames were off the network again and were not checked. Not
tried: an older file with iCloud `links` on a frame (tests cover reading
one), and a frame put back on 0.1.2 after saving in the new form, which
would not find its photo source.

## 0.1.4, 2026-12-27

0.1.4 adds the taps on the photos in landscape (left goes back a photo,
right shows the next one now, top holds the photo, bottom opens the panel)
and makes the touch that lights a dark screen do nothing else. Before the
release a build of the change was put on the FRAME156 RK809 frame and the
PF1007L, and the owner tried the taps on the PF1007L standing in landscape.

After 0.1.4 was published, each frame that was on the network was told to
check at once:

| Trial | Result |
| --- | --- |
| Update from the GitHub release, FRAME156 RK809 | It took 0.1.4, restarted into the other slot, validated it and recorded the trial as accepted, within two minutes. |
| Update from the GitHub release, PF1007L | The same. |

The two RK805 frames were not checked. Not reported from a frame: the taps
on the FRAME156, the PF1007L standing the other way up in landscape, holding
a photo, the touch that only lights the screen, and the memory used by the
three photos kept to go back to.

## Closed

| # | What | How it closed |
| --- | --- | --- |
| 3 | No release build existed from the merged code. The bundles checked here came from the cached builds of 2026-12-20 and were review copies. | 0.1.1 is built by `scripts/ota-build` from the tagged commit against the reviewed baseline, and its source bundle is made from that build. `SOURCES.txt` in the bundle names the commit and the file's SHA-256. |
| 4 | PF1007L had not been installed or updated on hardware with this firmware. | Qualified on one frame on 2026-12-22, as above. The owner approved lifting the hold and releasing 0.1.2 for both targets. |

## Reviewed

| Component | Finding |
| --- | --- |
| Buildroot source | legal-info does not save it. The bundle carries `buildroot-2026.08.tar.gz` and `nerves_system_br-1.35.2.tar`, which holds the six patches Nerves applies and the external tree. Both are pinned. |
| Toolchain | legal-info saves the toolchain's binary archive and no licence. The bundle drops the binaries and keeps the licence texts and crosstool-NG configuration from inside that archive. It adds the sources of what ships on the device: glibc 2.43 (LGPL-2.1-or-later) and GCC 15.3.0 for libgcc, libstdc++, libatomic, libgomp and libgfortran (GPL-3.0-or-later with the runtime exception). It also adds the build recipe, `nerves-project/toolchains` at `2e6b306` (v15.3.0), and crosstool-NG at `203a48c`. The glibc and GCC archives match crosstool-NG's own checksums. |
| Toolchain 15.3.1 | Mix compiles the application's C programs with toolchain 15.3.1. The libraries in the firmware come from Buildroot's 15.3.0. Both use GCC 15.3.0 and glibc 2.43, and nothing from glibc is linked statically. |
| `llvm-cmake` licence warning | FRAME156 only. It is a build-machine package, so nothing from it is in the firmware. No action. |
| `dejavu` "unknown" | PF1007L only. The licence text is saved. It is the permissive Bitstream Vera and DejaVu licence. |
| Radio drivers | Both upstream archives carry firmware, and the AIC8800 one also carries prebuilt modules. `scripts/driver_sources.py` keeps only the driver sources and notices. Rebuilt through Buildroot from those sources and the system's patches, all four modules are byte-identical to the ones in the candidates. See below. |
| PF1007L U-Boot | Source and its four patches are saved by legal-info and go into the bundle. |
| Kernel | Source, patches, configuration and device trees are in the bundle (`sources/linux-*`, `system/`). |
| Emerge renderer | A precompiled Rust library, built upstream with Skia compiled from source. The linked set is 101 crates on aarch64 and 100 on armv7. All are MIT, Apache-2.0, BSD, ISC, Zlib or similar. None is MPL, LGPL or GPL. Skia is BSD-3-Clause and builds in FreeType, libpng, zlib, libjpeg-turbo, Wuffs and possibly Expat. FreeType and libjpeg-turbo each ask for a credit, and the notice gives both. Licence texts and the full list are in `release/notices/emerge-0.5.1/`. |
| Picture Rail | Apache-2.0, by the owner's decision of 2026-12-21. `LICENSE` is at the top of the repository and goes into each bundle. |
| Fonts | Antonio and Noto Sans, SIL Open Font License 1.1. Both licence files are tracked. |
| Model weights | YuNet and GAIC, both MIT. Each licence file matches its upstream repository. |
| Erlang and Elixir packages | The 43 packages in the firmware's release are Apache-2.0 (34) or MIT (9). The bundle carries each package's licence files. `castore`, `nimble_pool` and `rustler_precompiled` declare Apache-2.0 but publish no licence file, upstream included, so the bundle adds the standard text. Elixir itself is Apache-2.0 and bundles Unicode data; its licence files for 1.20.4 are in `release/notices/elixir/`. Erlang/OTP is a system package. |

What the renderer review could not settle is in
`release/notices/emerge-0.5.1/crates.json`. The crate list is what cargo
compiles for the two targets, which can be more than the linker kept. The
Skia build options are read from the Emerge and rust-skia sources, not from
the upstream build log.

## Driver rebuild

Both drivers were rebuilt inside the cached Buildroot output of each
candidate, with `RK915_OVERRIDE_SRCDIR` and `AIC8800_OVERRIDE_SRCDIR` set to
the filtered sources with the system's patches applied. The installed
modules have the same SHA-256 as before the rebuild.

| Module | SHA-256 |
| --- | --- |
| `rk915.ko` | `8ef0cf6504d6d7ab2a856a27b8a04b943054ca44ac063f51a19d469e58d39392` |
| `aic8800_bsp.ko` | `966f85238fb1f608f71263306b562438f65a7a615010906a62e1dfbea7978e6b` |
| `aic8800_btlpm.ko` | `055b439fa23621444cef080a26eac268433f2badb38c135f3c17b14505cf859b` |
| `aic8800_fdrv.ko` | `8889af1514be39aa15c224e5a57ecadbdcb9c806d7e85455ef1db14611491ee4` |

The filtered archives are `rk915.tar`
(`07a85560f5c64f29d4de00c7fa81b08752618385fa4ad7eef75be1c83d70ec1e`) and
`aic8800.tar`
(`d24cc5194bec247e605e616262e54c3ff4477f997cc75d262bdbd636ec052e8b`).
Every other source in the bundle is the same file the build downloaded, so
the drivers are the only inputs that differ from the build. The whole system
was not rebuilt from the bundle.

## Source bundle

`scripts/source_bundle.py` writes `NAME-VERSION-source.tar.xz` and the
release's `NOTICE.txt` from a finished release build. It takes Buildroot's
legal-info, replaces the two driver archives and the toolchain binaries as
described above, and adds the system tree, the application and the notices.
`SOURCES.txt` in the bundle gives the release file's SHA-256, the commits it
was built from, the build steps and the SHA-256 of every archive and patch.

It refuses:

- inputs that do not match `scripts/source-pins.json`, including the
  toolchain archive;
- the unfiltered driver archives, links, compiled programs and build-machine
  paths;
- owner files and device payloads by name, in any letter case and when
  compressed. It also checks names inside archives it finds in the system
  tree, the application and the driver sources. It does not look inside the
  upstream package archives under `sources/`, `toolchain/` and `buildroot/`.
  Those are the files Buildroot and the pins verified.

With `--owner` it compares every file with the owner's hardware files. That
scan does open the upstream archives, and tar, gzip, xz and bzip2 files
nested up to four deep. It does not open zip or zstd files. Run it on the
owner's machine for every release.

While `scripts/source-pins.json` lists a hold for a target, or the tool
finds one itself (no licence, missing notices, no build record or one from
uncommitted changes, a missing firmware file, an
unbuilt or candidate firmware), it refuses to write a release bundle and
removes an earlier one and its notice. `--review` writes
`NAME-VERSION-source.review.tar.xz` for inspection.
`scripts/draft_release.py` does not accept that name.

Never publish Buildroot's raw legal-info directory. It contains the
unfiltered driver archives and the toolchain binaries.
