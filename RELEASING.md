# Releasing GoodMouse

How a new version gets from this repository to the [Releases page](https://github.com/JaNeinHub/GoodMouse/releases), and from there to every installed copy through the built-in updater.

Everything works with the Xcode Command Line Tools alone (`xcode-select --install`). Xcode is not needed.

## Signing

Releases are signed with the maintainer's own code-signing certificate (self-signed, kept in the login keychain; `build-app.sh` uses the identity named in `SIGN_IDENTITY`, by default the maintainer's). That signature matters twice:

- **Accessibility permission.** macOS identifies the app by bundle id and certificate, so users grant access once and keep it across updates.
- **Updates.** An installed GoodMouse only installs an update that carries the same certificate. A zip signed by anyone else, or modified after signing, is refused.

So: **always sign releases with the same certificate, and keep a backup of it** (the .p12 file and its password, outside the repository). Losing it means no installed copy can update itself any more; users would have to download the next version by hand and grant Accessibility again.

A self-signed certificate doesn't satisfy Gatekeeper: the first launch of a downloaded copy needs "Open Anyway" in System Settings → Privacy & Security. Only an Apple Developer ID signature plus notarization removes that (`sign-and-notarize.sh`, needs a paid Apple Developer account). Switching to a Developer ID later changes the certificate: installed copies would refuse that update, so the first Developer ID release has to be installed by hand once, and users grant Accessibility once more.

## Each release

### 1. Prepare and build
1. Set the new version in `VERSION`: `x.y` or `x.y.z` (e.g. `2.12` or `2.12.1`). A trailing letter (`2.12a`) marks a test build that counts as older than `2.12`; don't publish those.
2. Add a `## <version>` entry to `CHANGELOG.md`.
3. Build: `./build-app.sh --release`. It stops if the signing identity is missing (an ad-hoc release couldn't update itself), if translations are incomplete or if a test fails. Result: `dist/GoodMouse <version>/GoodMouse.app` and `GoodMouse-<version>.zip` next to it.
4. Try the app from the zip, then commit and push.

### 2. Publish on GitHub
1. **Releases → Draft a new release.**
   - Tag: `v<version>`, e.g. `v2.12` (created on publish). Title: `GoodMouse 2.12`.
   - Notes: the `CHANGELOG.md` entry. "View changelog" in the app opens this page.
   - Attach `GoodMouse-<version>.zip` from step 1, exactly that name: the updater looks for it.
2. Save it as a **draft** first and check the attached zip. Installed copies only see published releases (not drafts or pre-releases).
3. **Publish release.** From then on, every copy with automatic checks turned on shows the update within a day, and Check now shows it at once.

Never replace the zip of a published release with a different build. Publish a new version instead.

The README's download link points to `releases/latest`, so it picks up the new version automatically.

## Testing the updater without GitHub

The updater reads a hidden setting with a local feed in GitHub's format:

```sh
defaults write io.github.janeinhub.GoodMouse updateFeedURL "file:///path/to/feed.json"
```

`feed.json` needs `tag_name`, `html_url` and an `assets` entry whose `browser_download_url` is a `file://` URL of a release zip built with `--release`. Advanced options shows "Test source instead of GitHub" while it is set. Remove it afterwards with `defaults delete io.github.janeinhub.GoodMouse updateFeedURL`.
