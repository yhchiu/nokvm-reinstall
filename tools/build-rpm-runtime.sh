#!/usr/bin/env bash
# Build a DNF-capable runtime archive from the official EL9 library image.
# The digest is checked against the live Docker Hub tag, not a local file.
set -Eeuo pipefail
umask 077
usage() {
  cat <<'HELP'
Usage: tools/build-rpm-runtime.sh --distro almalinux9|rocky9 \
  --image docker.io/library/NAME@sha256:DIGEST --output /absolute/path/runtime.tar

Requires podman or docker. NAME is almalinux or rockylinux. The script
downloads the official-images library listing and the registry manifest for
tag 9, and refuses any other digest. A file already on disk is not accepted
as proof.
HELP
}
DISTRO= IMAGE= OUT=
while (($#)); do
  case "$1" in
    --distro) DISTRO=${2:?}; shift 2;;
    --image) IMAGE=${2:?}; shift 2;;
    --output) OUT=${2:?}; shift 2;;
    -h|--help) usage; exit 0;;
    *) echo "Unknown option: $1" >&2; exit 2;;
  esac
done
case $DISTRO in almalinux9|rocky9) ;; *) usage; exit 2;; esac
[[ $IMAGE =~ ^[^[:space:]]+@sha256:[a-f0-9]{64}$ ]] || { echo 'OCI image digest is mandatory' >&2; exit 2; }
[[ $OUT == /* && $OUT == *.tar && ! -e $OUT ]] || { echo 'Output must be a new absolute .tar path' >&2; exit 2; }
case $DISTRO in
  almalinux9)
    OFFICIAL_REPO=library/almalinux
    LIBRARY_URL=https://raw.githubusercontent.com/docker-library/official-images/master/library/almalinux
    ;;
  rocky9)
    OFFICIAL_REPO=library/rockylinux
    LIBRARY_URL=https://raw.githubusercontent.com/docker-library/official-images/master/library/rockylinux
    ;;
esac
[[ $IMAGE == "docker.io/${OFFICIAL_REPO}@sha256:"* || $IMAGE == "${OFFICIAL_REPO}@sha256:"* ]] || {
  echo "Image must be the official ${OFFICIAL_REPO} repository" >&2; exit 2;
}
nr_require_official_tag9() {
  local listing
  listing=$(curl --proto '=https' --tlsv1.2 -fsSL "$LIBRARY_URL")
  printf '%s\n' "$listing" | awk '
    $1 == "Tags:" {
      if ($0 ~ /minimal/) next
      line=$0
      gsub(/,/, "", line)
      n=split(line, a, /[[:space:]]+/)
      for (i=2; i<=n; i++) if (a[i] == "9") ok=1
    }
    END { exit !ok }
  ' || { echo 'Official library listing has no non-minimal tag 9' >&2; exit 1; }
}
nr_official_amd64_digest() {
  local token manifest
  token=$(curl --proto '=https' --tlsv1.2 -fsSL \
    "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${OFFICIAL_REPO}:pull")
  manifest=$(curl --proto '=https' --tlsv1.2 -fsSL \
    -H "Authorization: Bearer $(python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])' <<<"$token")" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://registry-1.docker.io/v2/${OFFICIAL_REPO}/manifests/9")
  python3 -c 'import json,sys
doc=json.load(sys.stdin)
for item in doc.get("manifests", []):
    plat=item.get("platform") or {}
    if plat.get("os")=="linux" and plat.get("architecture")=="amd64" and not plat.get("variant"):
        print(item["digest"])
        raise SystemExit
raise SystemExit("official tag 9 has no linux/amd64 manifest")' <<<"$manifest"
}
nr_require_official_tag9
published=$(nr_official_amd64_digest)
[[ ${IMAGE##*@} == "$published" ]] || {
  echo "Digest does not match official ${OFFICIAL_REPO}:9 amd64 ($published)" >&2; exit 1;
}
echo "Official digest checked: $published"
if command -v podman >/dev/null; then ENGINE=podman
elif command -v docker >/dev/null; then ENGINE=docker
else echo 'podman or docker required' >&2; exit 2; fi
TMP=$(mktemp "${OUT}.partial.XXXXXXXX")
CONTAINER=
cleanup() {
  if [[ -n $CONTAINER ]]; then "$ENGINE" rm -f "$CONTAINER" >/dev/null 2>&1 || :; fi
  rm -f -- "$TMP" "${TMP}.list"
}
trap cleanup EXIT
"$ENGINE" pull "$IMAGE"
CONTAINER=$("$ENGINE" create "$IMAGE" /bin/true)
"$ENGINE" export "$CONTAINER" > "$TMP"
# Check archive entries without executing it. Write the listing to a file:
# grep -q would close the pipe early and trip pipefail even when dnf exists.
tar -tf "$TMP" > "$TMP.list"
grep -Eq '(^|/)usr/bin/dnf$|(^|/)bin/dnf$' "$TMP.list" || {
  echo 'Export contains no dnf; pick a full RPM distro image, not minimal' >&2; exit 1;
}
rm -f "$TMP.list"
chmod 600 "$TMP"
mv -n -- "$TMP" "$OUT"
printf 'Runtime: %s\nOCI image: %s\n' "$DISTRO" "$IMAGE"
sha256sum "$OUT"
