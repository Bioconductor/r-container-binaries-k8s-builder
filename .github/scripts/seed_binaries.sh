#!/bin/bash
# seed_binaries.sh - Installs slow-to-compile CRAN packages from prebuilt binaries
# Usage: ./seed_binaries.sh <build-id> [package ...]   (default: duckdb)
#
# Publishes each package to the shared library and its tarball to the tarball
# directory, so build jobs find it installed instead of compiling it. Safe to
# rerun: anything already published is left alone (ADR 0001).

set -euo pipefail

if [ $# -lt 1 ]; then
    echo "Error: Invalid arguments"
    echo "Usage: $0 <build-id> [package ...]"
    exit 1
fi

# Sanitize names for DNS compliance (replace dots with hyphens, lowercase, remove special chars)
sanitize_name() {
    echo "$1" | tr '[:upper:]' '[:lower:]' | tr '.' '-' | tr -cd '[:alnum:]-'
}

truncate_build_id() {
    local full_id="$1"
    local version_suffix="${full_id: -3}"
    local date_part=$(echo "$full_id" | cut -d'-' -f1-3 | tr -d '-')
    local container_hint=$(echo "$full_id" | sed 's/^[0-9-]*-[0-9]*-//' | sed 's/-[^-]*$//' | cut -c1-4)
    echo "${date_part}-${container_hint}-${version_suffix}"
}

BUILD_ID=$(sanitize_name "$1")
shift
[ $# -gt 0 ] || set -- duckdb
BIOC_POD="bioc-$(truncate_build_id "${BUILD_ID}")"
NAMESPACE="ns-${BUILD_ID}"

timeout 600 kubectl exec -i "${BIOC_POD}" -n "${NAMESPACE}" -c bioc-main -- bash -s -- "$@" << 'EOS'
set -euo pipefail
SHARED_LIBRARY="${SHARED_LIBRARY:-/mnt/library}"
TARDIR="${TARDIR:-/mnt/tarballs}"
STAGEDIR="${STAGEDIR:-/mnt/.staging}"
STAGE_TAG="seed-$(hostname)-$$"
WORKDIR=$(mktemp -d)
trap 'rm -rf "${WORKDIR}" "${STAGEDIR}"/*".${STAGE_TAG}"' EXIT
mkdir -p "${SHARED_LIBRARY}" "${TARDIR}" "${STAGEDIR}" "${WORKDIR}/library"
cd "${WORKDIR}"

# r-universe builds CRAN packages per distribution and R minor version,
# including R-devel, which Posit Package Manager serves only as source.
CODENAME=$(. /etc/os-release && echo "${VERSION_CODENAME}")
R_MINOR=$(Rscript -e 'cat(sub("[.][0-9]+$", "", as.character(getRversion())))')
REPO="https://cran.r-universe.dev/bin/linux/${CODENAME}-$(uname -m)/${R_MINOR}"

for pkg in "$@"; do
    if [ -e "${SHARED_LIBRARY}/${pkg}" ] && compgen -G "${TARDIR}/${pkg}_*.tar.gz" > /dev/null; then
        echo "Skipping ${pkg}: already published"
        continue
    fi

    echo "Fetching ${pkg} from ${REPO}"
    Rscript -e 'a <- commandArgs(TRUE); if (!nrow(download.packages(a[1], ".", repos = a[2], type = "source"))) q(status = 1)' "${pkg}" "${REPO}"
    tarball=$(ls "${pkg}"_*.tar.gz)

    # The repository serves source when it has no matching binary. Installing
    # that would start the long compile this script exists to avoid.
    built=$(tar -xzOf "${tarball}" "${pkg}/DESCRIPTION" | sed -n 's/^Built: R \([0-9]*\.[0-9]*\)\..*/\1/p')
    if [ "${built}" != "${R_MINOR}" ]; then
        echo "Error: no ${pkg} binary for R ${R_MINOR} on ${CODENAME} (built: ${built:-source})" >&2
        exit 1
    fi

    R CMD INSTALL --library="${WORKDIR}/library" "${tarball}"
    # Check the compiled code loads here. library() would also need the
    # package's dependencies, which are not installed yet at setup.
    Rscript -e 'for (so in list.files(commandArgs(TRUE), "[.]so$", full.names = TRUE)) dyn.load(so)' "${WORKDIR}/library/${pkg}/libs"

    # Same name R CMD INSTALL --build gives the packages built by the jobs.
    platform=$(Rscript -e 'cat(R.version[["platform"]])')
    dest="${tarball%.tar.gz}_R_${platform}.tar.gz"
    cp "${tarball}" "${STAGEDIR}/${dest}.${STAGE_TAG}"
    mv -f "${STAGEDIR}/${dest}.${STAGE_TAG}" "${TARDIR}/${dest}"

    if [ ! -e "${SHARED_LIBRARY}/${pkg}" ]; then
        stage="${STAGEDIR}/library-${pkg}.${STAGE_TAG}"
        cp -r "${WORKDIR}/library/${pkg}" "${stage}"
        mv -T "${stage}" "${SHARED_LIBRARY}/${pkg}" || [ -d "${SHARED_LIBRARY}/${pkg}" ]
    fi
    echo "Published ${pkg} (${dest})"
done
EOS
