#!/usr/bin/env bash
# Best-effort shutdown signal to every builder
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../lib/ci.sh
. "${here}/../../lib/ci.sh"
# shellcheck source=../state.sh
. "${here}/../state.sh"

require_positive_int timeout-seconds "${TIMEOUT_SECONDS}"

# Signal in parallel so one slow host does not delay the others
signal() {
  local host="$1" marker="$2"
  if [[ -e "${CLAIMED_BUILDERS_DIR}/${host}" && ! -e "${EVICTED_BUILDERS_DIR}/${host}" ]]; then
    if ci_wait_until "${TIMEOUT_SECONDS}" 5 "${host}" ci_ssh "${host}" "touch ${marker}"; then
      notice "Signalled ${host}."
    else
      warn "Could not signal ${host} within ${TIMEOUT_SECONDS} seconds."
    fi
    return
  fi
  if ci_ssh -t 10 "${host}" "touch ${marker}" 2>/dev/null; then
    notice "Signalled ${host}."
  else
    notice "Skipping unreachable builder ${host} (unclaimed or evicted)."
  fi
}

pids=()
while IFS= read -r id; do
  signal "${BUILDER_PREFIX}-${id}" /tmp/builder_done &
  pids+=("$!")
done < <(builder_ids "${BUILDERS_JSON}")

# Failures are already reported as warnings; releasing is best effort by design.
ci_wait_all "${pids[@]}" || true
