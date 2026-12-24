#!/usr/bin/env bash
# Stay alive while the coordinator uses this runner as a remote builder.
# shellcheck source=../../lib/ci.sh
. "$(dirname "${BASH_SOURCE[0]}")/../../lib/ci.sh"

require_positive_int claim-timeout-seconds "${CLAIM_TIMEOUT_SECONDS}"
require_positive_int coordinator-timeout-seconds "${COORDINATOR_TIMEOUT_SECONDS}"
require_positive_int max-minutes "${MAX_MINUTES}"
require_positive_int max-silent-seconds "${MAX_SILENT_SECONDS}"

# Bound a wedged build on the machine that actually runs it; see the input's description for why the coordinator's own --max-silent-time does not cover this.
# Remote ssh-ng sessions read /etc/nix/nix.conf directly, so no daemon restart is needed, and this lands before the coordinator claims us.
printf 'max-silent-time = %s\n' "${MAX_SILENT_SECONDS}" | sudo tee -a /etc/nix/nix.conf >/dev/null
notice "Builds here fail after ${MAX_SILENT_SECONDS}s of silence."

claimed() { [[ -e /tmp/builder_claimed ]]; }

coordinator_active() {
  local status_json="$1"
  jq -e --arg host "${COORDINATOR_HOST}" '
    ($host | ascii_downcase) as $want
    | [.Peer // {} | .[] | select(
        (((.HostName // "") | ascii_downcase) == $want or (((.DNSName // "") | ascii_downcase) | startswith($want + ".")))
        and (.Online or .Active)
      )]
    | length > 0
  ' >/dev/null <<<"${status_json}"
}

released() {
  if [[ -e /tmp/builder_done ]]; then
    notice 'Released by the coordinator.'
    return 0
  fi
  notice "Serving... ($((SECONDS / 60))m)"
  local status_json
  # Local status can succeed while stopped; require a running backend without hiding CLI errors.
  if ! status_json="$(sudo tailscale status --json)" || [[ "$(jq -r .BackendState <<<"${status_json}")" != 'Running' ]]; then
    die 'Lost the tailnet link; exiting so the coordinator stops waiting on us.'
  fi
  if [[ -n "${COORDINATOR_HOST}" ]]; then
    if coordinator_active "${status_json}"; then
      coordinator_last_seen="${SECONDS}"
    else
      local offline_seconds=$((SECONDS - coordinator_last_seen))
      if ((offline_seconds >= COORDINATOR_TIMEOUT_SECONDS)); then
        warn "Coordinator ${COORDINATOR_HOST} has been unreachable on the tailnet for ${offline_seconds}s; exiting so the post steps can run."
        return 0
      fi
      notice "Coordinator ${COORDINATOR_HOST} is offline (${offline_seconds}s/${COORDINATOR_TIMEOUT_SECONDS}s)."
    fi
  fi
  return 1
}

ci_wait_until "${CLAIM_TIMEOUT_SECONDS}" 5 'the coordinator to claim this builder' claimed ||
  die "The coordinator did not claim this builder within ${CLAIM_TIMEOUT_SECONDS} seconds."

coordinator_last_seen="${SECONDS}"
notice 'Claimed; serving builds.'
if ! ci_wait_until "$((MAX_MINUTES * 60))" 60 'the coordinator to finish' released; then
  warn "Still unreleased after ${MAX_MINUTES} minutes; exiting so the post steps can run."
fi
