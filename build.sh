#!/bin/bash
# Builds the site in ./site from the latest GitHub release of each app in apps.txt:
# signed dnf, apt and F-Droid metadata and the files in static/, but not the packages.
# The server sends each package download to the same file in its GitHub release
# (server/nginx.conf), so a package's path in the metadata says where that file is:
#   rpm/<app>/<tag>/<asset>, deb/<app>/<tag>/<asset> and fdroid/repo/<app>__<tag>__<asset>.
# F-Droid only reads APKs at the top of repo/, hence the second form.
#
# Needs: gh (GH_TOKEN), gpg, createrepo_c, apt-ftparchive, rpm, bsdtar, appstreamcli compose (with an SVG
# loader for gdk-pixbuf), fdroid.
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

# catalog <name> <package>...: the AppStream catalog that Discover and GNOME Software list the apps
# from, in $work/appstream/<name>/: catalog.xml (empty without components) and icons/<size>/.
# appstreamcli compose reads the metainfo, .desktop file and icon in each package. A package that
# comes once per architecture counts once.
catalog() {
    local catalog=$1 out=$work/appstream/$1 pkg name tree metainfo
    shift
    mkdir -p "$out"
    : > "$out/catalog.xml"
    [ $# -gt 0 ] || return 0
    for pkg in "$@"; do
        case $pkg in
            *.rpm) name=$(rpm -qp --qf '%{NAME}' "$pkg") ;;
            *.deb) name=$(dpkg-deb -f "$pkg" Package) ;;
        esac
        tree=$out/trees/$name
        [ -e "$tree" ] && continue
        mkdir -p "$tree"
        case $pkg in
            *.rpm)
                rpm2cpio "$pkg" > "$out/package.cpio"
                cpio -idm --quiet -D "$tree" < "$out/package.cpio"
                ;;
            *.deb) dpkg-deb -x "$pkg" "$tree" ;;
        esac
        # The catalog tells the software center which package installs the app.
        for metainfo in "$tree"/usr/share/metainfo/*.xml; do
            if [ -e "$metainfo" ]; then
                sed -i "s|</component>|  <pkgname>$name</pkgname>\n</component>|" "$metainfo"
            fi
        done
    done
    # A component with errors (say, an icon that doesn't load) is left out, and the rest published.
    appstreamcli compose --no-net --origin=zakius --data-dir="$out" --icons-dir="$out/icons" "$out"/trees/* ||
        echo "Some components were left out of the $catalog catalog."
    # compose leaves out the origin, which names the folder the software center keeps the icons in.
    zcat "$out/zakius.xml.gz" | sed 's|^<components version="1.0">$|<components version="1.0" origin="zakius">|' \
        > "$out/catalog.xml"
}

# dnf: the packages aren't signed, the metadata with their checksums is (repo_gpgcheck in zakius.repo).
createrepo_c --quiet --no-database "$site/rpm"
catalog rpm "$site"/rpm/*/*/*.rpm
# dnf's appstream plugin installs these for the software center, as Copr's repositories have them.
mv "$work/appstream/rpm/catalog.xml" "$work/appstream/rpm/appstream.xml"
tar -cf "$work/appstream/rpm/appstream-icons.tar" -C "$work/appstream/rpm/icons" .
modifyrepo_c --compress-type=gz --mdtype=appstream "$work/appstream/rpm/appstream.xml" "$site/rpm/repodata"
modifyrepo_c --compress-type=gz --mdtype=appstream-icons "$work/appstream/rpm/appstream-icons.tar" "$site/rpm/repodata"
gpg --batch --yes --armor --detach-sign "$site/rpm/repodata/repomd.xml"

# apt: the suite stable ("deb [signed-by=...] https://repo.zakius.xyz/deb stable main"), with the
# AppStream catalog in dep11/, and the same packages as a flat repository ("... /deb ./"), which
# can't carry a catalog and is there for the machines set up with it.
(
    cd "$site/deb"
    apt-ftparchive packages . > Packages
    gzip -9kn Packages
    apt-ftparchive -o APT::FTPArchive::Release::Origin=zakius -o APT::FTPArchive::Release::Label=zakius \
        release . > Release
    gpg --batch --yes --clearsign -o InRelease Release
    gpg --batch --yes --armor --detach-sign -o Release.gpg Release

    main=dists/stable/main
    for arch in amd64 arm64; do
        mkdir -p "$main/binary-$arch" "$main/dep11"
        # apt-ftparchive --arch goes by file name (*_arm64.deb), which kwake's don't follow.
        awk -v RS= -v ORS='\n\n' -v arch="$arch" '$0 ~ "\nArchitecture: (" arch "|all)\n"' Packages \
            > "$main/binary-$arch/Packages"
        gzip -9kn "$main/binary-$arch/Packages"
        debs=()
        for deb in */*/*.deb; do
            case $(dpkg-deb -f "$deb" Architecture) in "$arch" | all) debs+=("$PWD/$deb") ;; esac
        done
        catalog "deb-$arch" "${debs[@]}"
        if [ -s "$work/appstream/deb-$arch/catalog.xml" ]; then
            appstreamcli convert "$work/appstream/deb-$arch/catalog.xml" "$main/dep11/Components-$arch.yml"
            gzip -9kn "$main/dep11/Components-$arch.yml"
        fi
    done
    # One icon tarball per size serves all architectures. apt fetches the .gz of a file in dep11/ only
    # when Release lists the file itself too, so both stay.
    mkdir -p "$work/appstream/dep11-icons"
    cp -r "$work"/appstream/deb-*/icons/. "$work/appstream/dep11-icons/"
    for dir in "$work"/appstream/dep11-icons/*/; do
        tar -cf "$main/dep11/icons-$(basename "$dir").tar" -C "$dir" .
        gzip -9kn "$main/dep11/icons-$(basename "$dir").tar"
    done
    apt-ftparchive -o APT::FTPArchive::Release::Origin=zakius -o APT::FTPArchive::Release::Label=zakius \
        -o APT::FTPArchive::Release::Suite=stable -o APT::FTPArchive::Release::Codename=stable \
        -o APT::FTPArchive::Release::Architectures="amd64 arm64" -o APT::FTPArchive::Release::Components=main \
        release dists/stable > "$work/Release"
    mv "$work/Release" dists/stable/Release
    gpg --batch --yes --clearsign -o dists/stable/InRelease dists/stable/Release
    gpg --batch --yes --armor --detach-sign -o dists/stable/Release.gpg dists/stable/Release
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
