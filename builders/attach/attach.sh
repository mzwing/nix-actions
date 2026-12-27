#!/usr/bin/env bash
# Claim builders until every target system is covered, registering active hosts in /etc/nix/machines and leaving remaining hosts pending for mid-build attachment
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Set before sourcing lib/ci.sh because _ci_ssh_opts captures CI_SSH_CONNECT_TIMEOUT at load time
CI_SSH_CONNECT_TIMEOUT=5
# shellcheck source=../../lib/ci.sh
. "${here}/../../lib/ci.sh"
# shellcheck source=../state.sh
. "${here}/../state.sh"

require_positive_int timeout-seconds "${TIMEOUT_SECONDS}"
require_non_negative_int settle-seconds "${SETTLE_SECONDS}"

rm -rf "${FLEET_DIR}"
mkdir -p "${CLAIMED_BUILDERS_DIR}" "${EVICTED_BUILDERS_DIR}"

# Nix passes no timeout options of its own to ssh, so this file is the only thing bounding a dead ssh-ng build connection.
# It matters because those connections stay open and silent for the whole of a slow compile: when the tailnet path drops under one it black-holes instead of resetting.
# Nix's worker reads the build-remote hook's verdict synchronously and that hook connects before answering, so one ssh blocked in read() freezes *every* concurrent build until the job hits its 6-hour limit.
# ControlMaster is deliberately absent here: build links must stay independent of each other and of the control plane in lib/ci.sh.
sudo mkdir -p /etc/ssh/ssh_config.d
sudo tee /etc/ssh/ssh_config.d/nix-builders.conf >/dev/null <<EOF
Host ${SSH_HOST_PATTERN}
  StrictHostKeyChecking no
  UserKnownHostsFile /dev/null
  BatchMode yes
  LogLevel ERROR
  ConnectTimeout 30
  ConnectionAttempts 3
  ServerAliveInterval 20
  ServerAliveCountMax 9
  TCPKeepAlive yes
EOF

hosts=()
systems=()
lines=()
while IFS=$'\t' read -r id system max_jobs; do
  host="${BUILDER_PREFIX}-${id}"
  hosts+=("${host}")
  systems+=("${system}")
  lines+=("ssh-ng://root@${host} ${system} - ${max_jobs} 1 big-parallel,benchmark")
done < <(jq -r '.include[] | [.id, .system, .maxJobs] | @tsv' <<<"${BUILDERS_JSON}")
((${#hosts[@]} > 0)) || die 'Builder matrix is empty.'
readarray -t required_systems < <(printf '%s\n' "${systems[@]}" | sort --unique)

# Claim builders concurrently; serial probing would charge the whole fleet for the slowest runner to boot.
# shellcheck disable=SC2329  # passed by name to ci_wait_until
try_claim_host() {
  local host="$1"
  [[ ! -e "${FLEET_DIR}/stop-claiming" ]] || return 0
  if ci_ssh -t 15 "${host}" 'touch /tmp/builder_claimed' >/dev/null 2>"${FLEET_DIR}/err.${host}"; then
    [[ ! -e "${FLEET_DIR}/stop-claiming" ]] || return 0
    rm -f "${FLEET_DIR}/err.${host}"
    touch "${CLAIMED_BUILDERS_DIR}/${host}"
    notice "Claimed ${host}."
    return 0
  fi
  return 1
}

missing_systems=()
refresh_missing_systems() {
  missing_systems=()
  local sys i found
  for sys in "${required_systems[@]}"; do
    found=false
    for i in "${!hosts[@]}"; do
      if [[ "${systems[i]}" == "${sys}" && -e "${CLAIMED_BUILDERS_DIR}/${hosts[i]}" ]]; then
        found=true
        break
      fi
    done
    [[ "${found}" == true ]] || missing_systems+=("${sys}")
  done
}

covered_at=''
# shellcheck disable=SC2329  # passed by name to ci_wait_until
attach_settled() {
  local unclaimed=0 host
  for host in "${hosts[@]}"; do
    [[ -e "${CLAIMED_BUILDERS_DIR}/${host}" ]] || unclaimed=$((unclaimed + 1))
  done
  ((unclaimed == 0)) && return 0

  refresh_missing_systems
  ((${#missing_systems[@]} > 0)) && return 1

  if [[ -z "${covered_at}" ]]; then
    covered_at="${SECONDS}"
    if ((SETTLE_SECONDS > 0)); then
      notice "Every target system has at least one builder; waiting up to ${SETTLE_SECONDS}s for ${unclaimed} remaining builder(s)."
    fi
  fi
  ((SECONDS - covered_at >= SETTLE_SECONDS))
}

# Run each host's claim loop independently so a slow optional probe cannot delay the settle window
claim_pids=()
for host in "${hosts[@]}"; do
  ci_wait_until "${TIMEOUT_SECONDS}" 5 "builder ${host}" try_claim_host "${host}" &
  claim_pids+=("$!")
done

ci_wait_until "${TIMEOUT_SECONDS}" 1 'required builder systems' attach_settled || true
touch "${FLEET_DIR}/stop-claiming"
for pid in "${claim_pids[@]}"; do
  kill "${pid}" 2>/dev/null || true
done
ci_wait_all "${claim_pids[@]}" || true

refresh_missing_systems
if ((${#missing_systems[@]} > 0)); then
  for host in "${hosts[@]}"; do
    if [[ ! -e "${CLAIMED_BUILDERS_DIR}/${host}" && -s "${FLEET_DIR}/err.${host}" ]]; then
      fail "${host}: $(tr '\n' ' ' <"${FLEET_DIR}/err.${host}")"
    fi
  done
  die "No builder became reachable within ${TIMEOUT_SECONDS} seconds for system(s): ${missing_systems[*]}"
fi

active_lines=()
pending_lines=()
pending_hosts=()
for i in "${!hosts[@]}"; do
  if [[ -e "${CLAIMED_BUILDERS_DIR}/${hosts[i]}" ]]; then
    active_lines+=("${lines[i]}")
  else
    pending_lines+=("${lines[i]}")
    pending_hosts+=("${hosts[i]}")
  fi
done

printf '%s\n' "${active_lines[@]}" | sudo tee "${MACHINES_FILE}" >/dev/null
if ((${#pending_lines[@]} > 0)); then
  printf '%s\n' "${pending_lines[@]}" >"${PENDING_MACHINES_FILE}"
  warn "Proceeding with ${#active_lines[@]}/${#hosts[@]} builder(s); pending for dynamic join: ${pending_hosts[*]}"
  for host in "${pending_hosts[@]}"; do
    if [[ -s "${FLEET_DIR}/err.${host}" ]]; then
      notice "${host}: $(tr '\n' ' ' <"${FLEET_DIR}/err.${host}")"
    fi
  done
else
  : >"${PENDING_MACHINES_FILE}"
fi
rm -f "${FLEET_DIR}"/err.*

sudo tee -a /etc/nix/nix.conf >/dev/null <<'EOF'
builders = @/etc/nix/machines
builders-use-substitutes = true
max-jobs = 0
EOF
sudo systemctl restart nix-daemon.service
