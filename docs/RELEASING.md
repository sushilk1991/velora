# Releasing Velora

The one rule: **a release is not done until the DMG is live in BOTH places
users get Velora** — the GitHub release (the in-app updater polls
`api.github.com/repos/sushilk1991/velora/releases/latest`) and the Homebrew
tap (`brew install --cask sushilk1991/tap/velora`, whose cask URL points at
the GitHub release asset). Shipping one without the other leaves either the
updater or `brew` serving a stale or broken version.

There is a project skill for this: ask the agent to "release" (or invoke
`/release`) and it follows this document end to end. The publish tail is
automated by `scripts/publish-release.sh`.

## The pipeline

```
VERSION bump + notes ─▶ PR merged to main ─▶ signed app ─▶ notarized DMG ─▶ GitHub release ─▶ Homebrew tap
  bump-version.sh                  make-app.sh    │      make-dmg.sh        └──── publish-release.sh ────┘
                                                  └─ verify-dmg.sh (run again by publish-release.sh)
```

The release round is committed and reviewed first; the DMG is built from
merged `main` afterwards, so the shipped bytes correspond to what is actually
on `main`.

## Prerequisites (once per machine)

- **Developer ID Application** identity in the keychain (team `JZFVKGDPU4`).
  For a new machine, see the signing kit notes (`scripts/make-signing-cert.sh`
  is only the *development* cert; distribution needs the real Developer ID).
- **Notary credentials** stored as the `velora-notary` keychain profile:
  `xcrun notarytool store-credentials velora-notary --apple-id <id> --team-id JZFVKGDPU4`
- **Provisioning profile** — iCloud entitlements make distribution builds fail
  closed without one. Use **"Mac Team Direct Provisioning Profile:
  com.sushil.velora"** (Developer ID, no ProvisionedDevices, expires 2044) —
  *not* the plain development "Mac Team Provisioning Profile". Find it:

  ```sh
  for p in ~/Library/Developer/Xcode/UserData/Provisioning\ Profiles/*.provisionprofile; do
    printf '%s → ' "$p"; security cms -D -i "$p" | plutil -extract Name raw -
  done
  export VELORA_PROVISIONING_PROFILE="<the Direct profile's path>"
  ```

- **Tap clone** at `~/Code/Github/homebrew-tap`
  (`git clone https://github.com/sushilk1991/homebrew-tap`); override with
  `VELORA_TAP_DIR` if it lives elsewhere.
- **`gh` authenticated** for `sushilk1991/velora`.

## Step by step

1. **Green tests.** `make test` — plus the manual permission-gated checks in
   CONTRIBUTING.md when the round touched them.

2. **Bump VERSION and write the notes** on a branch:

   ```sh
   ./scripts/bump-version.sh [patch|minor|major]   # writes VERSION, prints X.Y.Z
   ```

   Bump levels are in `scripts/bump-version.sh`: patch by default,
   `minor`/`major` for bigger rounds. Then write `docs/releases/vX.Y.Z.md` for
   that version. First line must be `# Velora X.Y.Z` — the file becomes the
   GitHub release body verbatim, and users read it in the in-app updater. Keep
   it to 1–5 short bullets on user-facing features, new functionality, and
   bug fixes. Lead with the changed behavior or fixed symptom. Omit a separate
   headline, implementation/tooling/build/test details, unchanged behavior,
   and privacy or data-preservation boilerplate. Use measurements only when
   verified. Finish with the `no-ai-slop` skill.

3. **Commit the release round and get it onto `main`** through a reviewed PR:

   ```sh
   git add VERSION Resources/Info.plist docs/releases/vX.Y.Z.md
   git commit -m "Release Velora X.Y.Z"
   git push -u origin <branch>
   gh pr create --base main
   ```

   Merge once checks pass. `publish-release.sh` refuses to run until VERSION is
   committed and matches `origin/main`.

4. **Build the DMG from merged `main`** (no bump: the version was decided in
   step 2):

   ```sh
   git checkout main && git pull --ff-only
   export VELORA_PROVISIONING_PROFILE="<Direct profile path>"
   ./scripts/make-dmg.sh release none
   git checkout -- Resources/Info.plist
   ```

   Output: `build/Velora-X.Y.Z.dmg` — signed, notarized, stapled, and already
   passed `verify-dmg.sh`, which also builds the bundled engine the way a
   fresh install does (`verify-engine-bootstrap.sh`: the bundled uv, the
   app's PATH, this Mac's Python). The first run on a machine fills
   `~/Library/Caches/velora-release-uv` with about 1 GB of wheels; later runs
   reuse it and take seconds. The script refuses to overwrite an existing DMG:
   **a version never ships twice** — if the artifact is wrong, bump again.

   Next to it, `build/Velora-X.Y.Z.dSYM.zip` holds the symbols of that DMG's
   executable, which ships stripped. **Keep it private:** never attach it to
   the GitHub release or the tap (its DWARF carries the builder's paths);
   `publish-release.sh` uploads only the DMG. Archive it, because
   `make clean` deletes `build/`:

   ```sh
   mkdir -p ~/Library/Developer/Velora/dSYMs
   cp -n build/Velora-X.Y.Z.dSYM.zip ~/Library/Developer/Velora/dSYMs/
   ```

   A user's crash report shows only addresses and the binary's UUID, and
   only this dSYM turns them into function names and lines. Unzip it, then
   run `atos -o Velora.app.dSYM -arch arm64 -l <load address> <address>…`
   with the `Velora` image's load address and frame addresses from the
   report.

   `make-app.sh` stamps `Resources/Info.plist` at build time with VERSION and
   a `CFBundleVersion` of `git rev-list --count HEAD`. The stamp left in the
   working tree is a build artifact: the committed plist is not authoritative
   and always lags by a commit, because the count is taken after the release
   commit lands. The final `git checkout` restores it so the tree is left
   clean rather than committing a stale count. The DMG carries the correct
   values regardless of what is committed.

5. **Publish everywhere:**

   ```sh
   ./scripts/publish-release.sh --dry-run   # sanity-check the plan
   ./scripts/publish-release.sh
   ```

   This creates the full GitHub release (tag `vX.Y.Z`, title `Velora X.Y.Z`,
   body from the notes file, asset `Velora-X.Y.Z.dmg`, target `main` — never
   draft or prerelease, which the updater cannot see), verifies
   `/releases/latest` now serves the new tag and the asset URL downloads,
   then bumps `Casks/velora.rb` (version + sha256), commits
   `Update Velora to X.Y.Z`, and pushes the tap. It is safe to re-run after a
   partial publish — each completed stage is detected and skipped.

6. **Done gate** (publish-release.sh checks the first two; eyeball the third):

   - `gh api repos/sushilk1991/velora/releases/latest --jq .tag_name` → `vX.Y.Z`
   - the cask download URL returns 200
   - `brew update && brew fetch --cask sushilk1991/tap/velora` pulls the new
     version with a matching checksum

## Troubleshooting

- **`distribution builds require VELORA_PROVISIONING_PROFILE`** — export the
  Direct profile path (see prerequisites; the UUID filename changes when the
  profile is regenerated, so search by name).
- **`no valid notarytool credentials`** — re-store the `velora-notary`
  profile; app-specific passwords expire when the Apple ID password changes.
- **Notarization `Invalid`** — read `build/notarytool-<version>-log.json`;
  every issue names the offending file.
- **`the bundled engine does not build on this Mac's Python`** — uv's own
  error is printed above it. A missing wheel for the Python it picked
  (0.29.2: Homebrew 3.15, no `mlx` cp315 wheel) means every new install
  would fail the same way: keep `requires-python` in `engine/pyproject.toml`
  below that version, run `uv lock`, and confirm
  `engine/tests/test_lock_wheels.py` passes. A download error is the
  network; re-run.
- **`distribution executable is not stripped` / `contains the self-test
  harness`** — the DMG was not built by this `make-dmg.sh` (for example, by a
  checkout from before the strip step). Rebuild it with a new version.
- **Release exists with a different asset** — that version already shipped
  with different bytes. Never replace it: bump the version and release again.
- **Tap pushed before the GitHub release** (broken `brew install`) — run
  `publish-release.sh`; it creates the missing release, verifies the URL, and
  leaves the tap as-is once the sha matches.

## Why it's shaped this way

- The updater trusts `/releases/latest`, so a draft, prerelease, or missing
  release silently strands every installed copy on the old version.
- The cask URL embeds the release asset, so the tap must always publish
  *after* the GitHub release, with the sha256 of the exact shipped DMG.
- `make-dmg.sh` fails closed at every stage (identity, profile, notarization,
  verification) rather than producing a DMG that downloaded users cannot open.
- The DMG's executable is stripped and compiled without the self-test
  harness (`VELORA_DISTRIBUTION` leaves out `Sources/Velora/Selftest`);
  `verify-dmg.sh` checks both. Run `--selftest` from a checkout build. The
  private dSYM archive is the only copy of the shipped binary's symbols.
- `scripts/test-publish-release.sh` (part of `make test`) pins the publish
  script's preconditions and plan so this document and the automation cannot
  silently drift apart.
