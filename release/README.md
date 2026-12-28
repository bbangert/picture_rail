# Offline release procedure

Both targets are cleared for distribution. Read [clearance.md](clearance.md)
first. Only stable GitHub releases are visible to provisioned devices. Keep
tests local or in drafts.

Publishing a stable release also publishes the owner's manual (`docs/`)
from that release's tag, so the manual describes the newest release.

Releases are not signed. A device installs the file named for its target
from the newest stable release, so control of the repository's releases is
the only protection. Keep the GitHub account and release permissions tight.

1. Review a clean FRAME156 candidate and keep its exact baseline.json. Every
   release must reproduce it. A kernel or module change produces a new
   baseline and requires a new private installation.
2. Run the isolated build per target with `--keep-work`: the next step
   reads the folder it prints. Remove that folder once the bundle is made;
   each holds tens of gigabytes. Use the same new stable version for
   application and tag. Name the files `pf1007l-VERSION.fw` and
   `rk3326_frame156-BASELINEID-VERSION.fw`. Omitting a target pauses its
   updates. A later release must include that target to reach those devices.
   A device only moves to a higher version, and never retries a version
   whose trial failed. Correct failures with a newer version.
   With the version, give the version to come in `PictureRail.WhatsNew`
   that version and the day the release is published: the frame's What's
   new page lists it, and the tests fail until the new version has an entry.
3. Add NOTICE.txt and one reviewed `TARGET-VERSION-source.tar.xz` per asset.
   For each build, run `make -C WORK/SYSTEM/.nerves/artifacts/NAME legal-info`,
   then `python3 scripts/source_bundle.py TARGET VERSION WORK --gather
   --inputs PRIVATE_DIRECTORY --output RELEASE_DIRECTORY`, where WORK is the
   directory `ota-build` printed. Add one `--owner IDENTITY DIRECTORY` per
   hardware profile on the owner's machine. The tool writes the bundle and
   its section of NOTICE.txt. It refuses while `scripts/source-pins.json` lists
   a hold. No hold is listed now; clearance.md records the ones that closed.
   After hardware, recovery, legal and owner approval, independently record
   an approval JSON with version, licenses, hardware, recovery, owner_approved
   (all four flags true) and hashes mapping every basename to lowercase SHA-256.
   Review the proposed tag tree before authorizing a tag. Verify with
   `python3 scripts/draft_release.py DIRECTORY --approval APPROVAL.json`.
   Only with separate draft authorization and an existing approved tag, append
   `--create-draft`. This uploads the allowlist, downloads it and verifies it
   again. Stable publication requires separate authorization.

Withdrawal cannot undo installations or prevent a previously downloaded
trial. If the account or a release is compromised, stop distribution and
reinstall affected frames from a private installer.
