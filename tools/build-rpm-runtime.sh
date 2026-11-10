#!/usr/bin/env bash
# Build a DNF-capable runtime archive from a user-pinned official OCI image.
# No privileged container startup; export reads only image filesystem.
set -Eeuo pipefail
umask 077
usage() {
  cat <<'HELP'
Usage: tools/build-rpm-runtime.sh --distro almalinux9|rocky9 \
  --image REGISTRY/IMAGE@sha256:DIGEST --output /absolute/path/runtime.tar

Requires podman or docker. The caller must independently verify the OCI
image publisher and digest; exporting an image does not verify its provenance.
Pass the printed SHA256 to rescue prepare --rpm-runtime-sha256.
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
if command -v podman >/dev/null; then ENGINE=podman
elif command -v docker >/dev/null; then ENGINE=docker
else echo 'podman or docker required' >&2; exit 2; fi
TMP=$(mktemp "${OUT}.partial.XXXXXXXX")
CONTAINER=
cleanup() {
  if [[ -n $CONTAINER ]]; then "$ENGINE" rm -f "$CONTAINER" >/dev/null 2>&1 || :; fi
  rm -f -- "$TMP"
}
trap cleanup EXIT
"$ENGINE" pull "$IMAGE"
CONTAINER=$("$ENGINE" create "$IMAGE" /bin/true)
"$ENGINE" export "$CONTAINER" > "$TMP"
# Check archive entries without executing it. Runtime distro is also checked
# after staging in the RAM rescue builder.
tar -tf "$TMP" | grep -Eq '(^|/)usr/bin/dnf$|(^|/)bin/dnf$' || {
  echo 'Export contains no dnf; pick a full RPM distro image, not minimal' >&2; exit 1;
}
chmod 600 "$TMP"
mv -n -- "$TMP" "$OUT"
printf 'Runtime: %s\nOCI image: %s\n' "$DISTRO" "$IMAGE"
sha256sum "$OUT"
