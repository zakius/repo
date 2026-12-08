# repo

dnf, apt and F-Droid repositories at <https://repo.zakius.xyz> for the apps in
[apps.txt](apps.txt): the latest GitHub release of each, with signed metadata. The
packages stay on GitHub: the server redirects each rpm and deb download there, and
streams each APK from there (F-Droid doesn't follow redirects), keeping an APK until
nobody has downloaded it for 5 days.

- [build.sh](build.sh) builds the site; [the publish workflow](.github/workflows/publish.yml)
  runs it and force-pushes the result to the `site` branch. An app's release workflow
  starts it with a `release` repository dispatch (secret `REPO_DISPATCH_TOKEN` in that
  repository: a fine-grained token with Contents read and write on this one).
- Discover and GNOME Software list the apps from the AppStream catalogs that build.sh makes
  from the metainfo, .desktop file and icon in each package: `appstream` in the dnf
  repodata, and `dep11/` in the apt suite `stable` (`deb [...] https://repo.zakius.xyz/deb stable main`).
  The flat apt repository (`... /deb ./`) has the same packages but can't carry a catalog.
- [server/](server) runs on oracle in `~/repo`: nginx, and a loop that pulls the `site`
  branch every minute. While its containers restart, an APK request gets a 404 that
  Cloudflare may keep serving afterwards; purge that URL from Cloudflare's cache.
- Secrets here: `GPG_PRIVATE_KEY` (dnf and apt metadata), `FDROID_KEYSTORE` (base64
  PKCS12) and `FDROID_KEYSTORE_PASS`.

To add an app, add its repository name to apps.txt. Its release needs .rpm, .deb or .apk
assets, and its release workflow should send the dispatch:

```yaml
- name: Update repo.zakius.xyz
  env: { GH_TOKEN: "${{ secrets.REPO_DISPATCH_TOKEN }}" }
  run: gh api repos/zakius/repo/dispatches -f event_type=release
```
