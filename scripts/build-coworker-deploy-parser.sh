#!/usr/bin/env bash
# Cross-builds the Windows amd64 deployment parser used by the coworker
# deployment scripts. Release CI runs this and ships the result in the Windows
# zip's coworker-deploy\ folder; run it locally to confirm the parser source and
# its dependencies still build.
#
# Usage: scripts/build-coworker-deploy-parser.sh <output-path>
# stdout: one line, "<sha256>  <output file name>" (sha256sum format).
#
# No digest is pinned anywhere: it depends on the Go toolchain, and the shipped
# bytes are trusted through the release zip's entry in checksums.txt.
set -euo pipefail

if [[ $# -ne 1 || -z "$1" ]]; then
  echo "usage: $0 <output-path>" >&2
  exit 2
fi

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
output_dir="$(dirname "$1")"
mkdir -p "${output_dir}"
output_path="$(cd "${output_dir}" && pwd)/$(basename "$1")"

cd "${repo_root}"
# GOFLAGS/GOEXPERIMENT are dropped and GOENV disabled so neither an ambient
# environment nor a `go env -w` file can change the build flags.
env -u GOFLAGS -u GOEXPERIMENT GOENV=off \
  GOOS=windows GOARCH=amd64 GOAMD64=v1 CGO_ENABLED=0 \
  go build -trimpath -buildvcs=false -mod=readonly -o "${output_path}" ./cmd/coworker-deploy-parser

if [[ ! -s "${output_path}" ]]; then
  echo "build produced no output at ${output_path}" >&2
  exit 1
fi

if command -v sha256sum >/dev/null 2>&1; then
  digest="$(sha256sum "${output_path}" | cut -d' ' -f1)"
else
  digest="$(shasum -a 256 "${output_path}" | cut -d' ' -f1)"
fi
echo "built ${output_path}" >&2
printf '%s  %s\n' "${digest}" "$(basename "${output_path}")"
