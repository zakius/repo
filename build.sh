#!/bin/bash
# Builds the site in ./site from the latest GitHub release of each app in apps.txt:
# signed dnf, apt and F-Droid metadata and the files in static/, but not the packages.
# The server sends each package download to the same file in its GitHub release
# (server/nginx.conf), so a package's path in the metadata says where that file is:
#   rpm/<app>/<tag>/<asset>, deb/<app>/<tag>/<asset> and fdroid/repo/<app>__<tag>__<asset>.
# F-Droid only reads APKs at the top of repo/, hence the second form.
#
# Needs: gh (GH_TOKEN), gpg, createrepo_c, apt-ftparchive, fdroid.
# Environment: GPG_PRIVATE_KEY (armored), FDROID_KEYSTORE (base64 PKCS12), FDROID_KEYSTORE_PASS.
set -euo pipefail

site=$PWD/site
work=$(mktemp -d)
rm -rf "$site"
cp -r static "$site"
mkdir -p "$site/rpm" "$site/deb" "$work/fdroid/repo"

export GNUPGHOME=$work/gnupg
mkdir -m 700 "$GNUPGHOME"
gpg --batch --quiet --import <<< "$GPG_PRIVATE_KEY"
gpg --armor --export > "$site/zakius.asc"
gpg --export > "$site/zakius.gpg"

while read -r app; do
    case $app in '' | '#'*) continue ;; esac
    tag=$(gh api "repos/zakius/$app/releases/latest" --jq .tag_name)
    for asset in $(gh api "repos/zakius/$app/releases/tags/$tag" --jq '.assets[].name'); do
        case $asset in
            *.rpm) dest=$site/rpm/$app/$tag/$asset ;;
            *.deb) dest=$site/deb/$app/$tag/$asset ;;
            *.apk) dest=$work/fdroid/repo/${app}__${tag}__$asset ;;
            *) continue ;;
        esac
        # The publish workflow compares this list with the published one; an asset added to an
        # existing release (Courier's rpm comes a few minutes after the release) counts as a change.
        echo "$app $tag $asset" >> "$site/releases.txt"
        mkdir -p "$(dirname "$dest")"
        gh release download "$tag" -R "zakius/$app" -p "$asset" -O "$dest"
    done
done < apps.txt

# dnf: the packages aren't signed, the metadata with their checksums is (repo_gpgcheck in zakius.repo).
createrepo_c --quiet --no-database "$site/rpm"
gpg --batch --yes --armor --detach-sign "$site/rpm/repodata/repomd.xml"

# apt: a flat repository ("deb [signed-by=...] https://repo.zakius.xyz/deb ./").
(
    cd "$site/deb"
    apt-ftparchive packages . > Packages
    gzip -9kn Packages
    apt-ftparchive -o APT::FTPArchive::Release::Origin=zakius -o APT::FTPArchive::Release::Label=zakius \
        release . > Release
    gpg --batch --yes --clearsign -o InRelease Release
    gpg --batch --yes --armor --detach-sign -o Release.gpg Release
)

# F-Droid
base64 -d <<< "$FDROID_KEYSTORE" > "$work/fdroid/keystore.p12"
cp fdroid-config.yml "$work/fdroid/config.yml"
chmod 600 "$work/fdroid/config.yml"
(cd "$work/fdroid" && fdroid update --create-metadata --pretty)
mkdir -p "$site/fdroid"
cp -r "$work/fdroid/repo" "$site/fdroid/"
# status/ describes the machine that ran fdroid, which clients don't read.
rm -r "$site/fdroid/repo/status"

find "$site" \( -name '*.rpm' -o -name '*.deb' -o -name '*.apk' \) -delete
find "$site" -type d -empty -delete
rm -rf "$work"
