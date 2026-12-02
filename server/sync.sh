#!/bin/sh
# Every minute: if the site branch has a new commit, check it out into /data/<commit>
# and point /data/current at it in one rename. The previous checkout stays for clients
# that are partway through reading its metadata; older ones are removed.
url=https://github.com/zakius/repo
cd /data || exit 1
while true; do
    head=$(git ls-remote "$url" refs/heads/site | cut -f1)
    if [ -n "$head" ]; then
        touch /tmp/ok
        old=$(readlink current)
        if [ "$head" != "$old" ]; then
            rm -rf new
            if git clone -q --depth 1 -b site "$url" new; then
                sha=$(git -C new rev-parse HEAD)
                rm -rf new/.git "$sha"
                mv new "$sha"
                ln -sfn "$sha" current.new
                mv -T current.new current
                echo "now serving $sha"
                for d in $(find . -mindepth 1 -maxdepth 1 -type d); do
                    case ${d#./} in "$sha" | "$old") ;; *) rm -rf "$d" ;; esac
                done
            fi
        fi
    fi
    sleep 60
done
