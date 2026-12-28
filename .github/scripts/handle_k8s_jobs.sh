#!/bin/bash
# handle_k8s_jobs.sh - handles and processes completed Bioconductor build jobs
# Usage: ./handle_k8s_jobs.sh <build-id> <success_packages.txt> <failed_packages.txt>

# Validate input parameters
if [ $# -ne 3 ]; then
    echo "Error: Invalid arguments"
    echo "Usage: $0 <build-id> <success-packages-file> <failed-packages-file>"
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
BUILD_ID_SHORT=$(truncate_build_id "$BUILD_ID")
SUCCESS_PKGS=$2
FAILED_PKGS=$3
BIOC_POD="bioc-${BUILD_ID_SHORT}"
NAMESPACE="ns-${BUILD_ID}"

DISPATCHED_PKGS="logs/dispatched-packages.txt"

# Jobs whose results were recorded by this run. The workflow deletes them only
# after the results are pushed, so a failed push loses nothing: the next run
# finds the same finished jobs and records them again.
HANDLED_JOBS_FILE="${HANDLED_JOBS_FILE:-/tmp/handled-jobs.txt}"
: > "${HANDLED_JOBS_FILE}"

# GitHub rejects a push containing any file over 100 MB, so cap committed logs.
MAX_LOG_BYTES="${MAX_LOG_BYTES:-10485760}"

TMP_LOG=$(mktemp)
trap 'rm -f "${TMP_LOG}"' EXIT

# Create directory structure
mkdir -p "logs"

add_pkg() {
    grep -qxF -- "$1" "$2" 2>/dev/null || echo "$1" >> "$2"
}

remove_pkg() {
    [ -f "$2" ] || return 0
    awk -v pkg="$1" '$0 != pkg' "$2" > "$2.tmp" && mv "$2.tmp" "$2"
}

# Safe to repeat for the same job; the latest result replaces an earlier one.
record_result() {
    local pkg="$1" result="$2"
    add_pkg "${pkg}" "${DISPATCHED_PKGS}"
    if [ "${result}" = "success" ]; then
        remove_pkg "${pkg}" "${FAILED_PKGS}"
        add_pkg "${pkg}" "${SUCCESS_PKGS}"
    else
        remove_pkg "${pkg}" "${SUCCESS_PKGS}"
        add_pkg "${pkg}" "${FAILED_PKGS}"
    fi
}

# Write a log to its committed location, keeping only the start and end if it
# is over MAX_LOG_BYTES. An optional third argument is written as a first line.
save_log() {
    local src="$1" dest="$2" header="${3:-}" size half
    : > "${dest}"
    [ -z "${header}" ] || echo "${header}" > "${dest}"
    size=$(wc -c < "${src}")
    if [ "${size}" -le "${MAX_LOG_BYTES}" ]; then
        cat "${src}" >> "${dest}"
        return
    fi
    half=$((MAX_LOG_BYTES / 2))
    {
        head -c "${half}" "${src}"
        printf '\n\n[... log truncated: %s of %s bytes omitted ...]\n\n' "$((size - 2 * half))" "${size}"
        tail -c "${half}" "${src}"
    } >> "${dest}"
    echo "  Log truncated from ${size} bytes"
}

# Fetch a package log into TMP_LOG.
# Returns 0 if copied, 1 if the cluster confirms there is no log, and 2 if we
# could not tell (e.g. API timeout), which says nothing about the build.
# Bounded so a stalled NFS mount cannot hang this workflow run.
fetch_log() {
    local remote="/mnt/logs/$1.log" state
    state=$(timeout 60 kubectl exec "${BIOC_POD}" -n "${NAMESPACE}" -- \
            sh -c "if [ -f '${remote}' ]; then echo present; else echo missing; fi" 2>/dev/null)
    case "${state}" in
        present) ;;
        missing) return 1 ;;
        *) return 2 ;;
    esac
    timeout 120 kubectl cp "${BIOC_POD}:${remote}" "${TMP_LOG}" -n "${NAMESPACE}" >/dev/null 2>&1 || return 2
}

# Get all jobs in namespace with app=bioc-builder label
if ! JOBS=$(kubectl get jobs -n ${NAMESPACE} -l app=bioc-builder -o custom-columns=NAME:.metadata.name,PKG:.metadata.labels.pkg --no-headers); then
    echo "Error: could not list jobs in ${NAMESPACE}"
    exit 1
fi

# Process jobs
echo "${JOBS}" | while read -r JOB_NAME PKG; do
    if [ -z "${JOB_NAME}" ]; then
        continue
    fi
    
    echo "Processing job: ${JOB_NAME} (Package: ${PKG})..."

    # Get job status
    SUCCEEDED=$(kubectl get job "${JOB_NAME}" -n ${NAMESPACE} \
                -o jsonpath='{.status.conditions[?(@.type=="Complete")].status}')
    FAILED=$(kubectl get job "${JOB_NAME}" -n ${NAMESPACE} \
             -o jsonpath='{.status.conditions[?(@.type=="Failed")].status}')

    # Skip if job is still running
    if [ "$SUCCEEDED" != "True" ] && [ "$FAILED" != "True" ]; then
        echo "  Job still in progress, skipping..."
        continue
    fi

    # Pods killed by activeDeadlineSeconds report reason DeadlineExceeded;
    # the Job then fails with BackoffLimitExceeded once retries run out.
    DEADLINE_PODS=$(kubectl get pods -n ${NAMESPACE} -l job-name="${JOB_NAME}" \
                    -o jsonpath='{range .items[?(@.status.reason=="DeadlineExceeded")]}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep -c . || true)

    # Copy logs from PVC via bioc pod
    echo "  Copying logs from cluster..."
    fetch_log "${PKG}"
    FETCH_STATUS=$?
    if [ "${FETCH_STATUS}" -eq 2 ]; then
        echo "::warning::Could not fetch the log for ${PKG}; leaving its job for the next run"
        continue
    fi

    LOG_DIR="logs/${PKG}"
    mkdir -p "${LOG_DIR}"

    if [ "${FETCH_STATUS}" -eq 1 ]; then
        echo "  Log file not found, marking as failed..."
        if [ "${DEADLINE_PODS}" -gt 0 ]; then
            echo "Build failed: ${DEADLINE_PODS} pod attempt(s) exceeded activeDeadlineSeconds (possible NFS hang); log file missing" > "${LOG_DIR}/build-fail.log"
        else
            echo "Build failed: Log file missing" > "${LOG_DIR}/build-fail.log"
        fi
        record_result "${PKG}" fail
    else
        # Check for both download and successful packaging
        TARBALL_EXISTS=0
        if grep -qE "/${PKG}_[^[:space:]]+\.tar\.gz" "${TMP_LOG}" && \
           grep -q "packaged installation of.*${PKG}_.*\.tar\.gz" "${TMP_LOG}"; then
            TARBALL_EXISTS=1
            echo "  Verified package download and successful packaging"
        fi

        # Determine final status
        if [ "$SUCCEEDED" = "True" ] && [ $TARBALL_EXISTS -eq 1 ]; then
            save_log "${TMP_LOG}" "${LOG_DIR}/build-success.log"
            echo "  Build succeeded with verified packaging"
            record_result "${PKG}" success
        else
            # The log may be from an earlier attempt if a later one was
            # killed by the deadline before it could publish its own.
            HEADER=""
            if [ "${DEADLINE_PODS}" -gt 0 ]; then
                HEADER="Build failed: ${DEADLINE_PODS} pod attempt(s) exceeded activeDeadlineSeconds (possible NFS hang); log below may be from an earlier attempt"
            fi
            save_log "${TMP_LOG}" "${LOG_DIR}/build-fail.log" "${HEADER}"
            echo "  Build failed or package verification failed"
            record_result "${PKG}" fail
        fi
    fi

    echo "${JOB_NAME}" >> "${HANDLED_JOBS_FILE}"
done

echo "Jobs handled for build: ${BUILD_ID} (namespace: ${NAMESPACE})"

# Update README with current build status
echo "Updating README with build status..."
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f "${SCRIPT_DIR}/update_readme.py" ]; then
    # Install requests library if not already installed
    pip3 install requests >/dev/null 2>&1 || true
    python3 "${SCRIPT_DIR}/update_readme.py"
else
    echo "Warning: update_readme.py not found, skipping README update"
fi
