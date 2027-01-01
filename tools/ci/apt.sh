#!/bin/sh
# apt.sh PACKAGE... - install packages of the lists in /etc/apt on a runner.
#
# APT_KEEP names a folder that a workflow caches. Its packages install without a mirror, and an empty one
# receives what arrived. A mirror that stalls took a whole job: one update hung for 583 s, and one
# download of 37 MB took 285 s. So each transfer stops after a time and starts again up to three
# times, and the packages that arrived stay. The install itself runs once, since a stopped one
# leaves half a package.
set -eu
keep=${APT_KEEP:-}
if [ -n "$keep" ] && ls "$keep"/*.deb >/dev/null 2>&1; then
  sudo dpkg --install "$keep"/*.deb && exit 0
  # The runner's image changed since. The mirror has what the kept packages lack.
  echo "apt: the kept packages do not install here" >&2
fi
transfer() {
  for limit in 60 90 150; do
    sudo timeout -k 5 "$limit" apt-get -q -o Acquire::http::Timeout=15 -o Acquire::https::Timeout=15 "$@" && return 0
    echo "apt: no end within $limit s, or a failure: $1" >&2
  done
  return 1
}
transfer update
sudo apt-get clean
transfer install -y --fix-broken --no-install-recommends --download-only "$@"
if [ -n "$keep" ]; then
  mkdir -p "$keep"
  cp /var/cache/apt/archives/*.deb "$keep" 2>/dev/null || true
fi
sudo apt-get install -y -q --fix-broken --no-install-recommends "$@"
