#!/usr/bin/env bash
# Build every scheduled target and report both halves of the result.
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../lib/ci.sh
. "${here}/../../lib/ci.sh"
# shellcheck source=../../builders/state.sh
. "${here}/../../builders/state.sh"

require_positive_int timeout-minutes "${BUILD_TIMEOUT_MINUTES}"
require_positive_int max-silent-seconds "${MAX_SILENT_SECONDS}"
require_positive_int builder-probe-seconds "${BUILDER_PROBE_SECONDS}"
require_file 'the scheduled targets file' "${TARGETS_FILE}"
# Nix builtins.readFile rejects relative path strings in impure mode
TARGETS_FILE="$(realpath "${TARGETS_FILE}")"

LOST_BUILDERS_FILE="$(mktemp)"
JOINED_BUILDERS_FILE="$(mktemp)"
PROBE_WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${LOST_BUILDERS_FILE}" "${JOINED_BUILDERS_FILE}" "${PROBE_WORK_DIR}"' EXIT

build_systems="$(jq -c '[.[].system] | unique' "${TARGETS_FILE}")"
: >"${BUILD_LOG}"

# One deadline for the whole step, shared by every pass. Giving each pass its own
# budget could add up past the runner's 6-hour limit, and hitting that limit
# cancels the job -- which makes `if: !cancelled()` false for every step after
# this one, so the firn flush never runs
deadline=$((SECONDS + BUILD_TIMEOUT_MINUTES * 60))

# Realise every scheduled target, streaming the out-paths to the step summary and
# the full log to the artifact file. Returns nix's own status.
run_build() {
  local budget=$((deadline - SECONDS)) status=0 watcher=''
  ((budget > 0)) || return 124

  pass_log_line=$(($(wc -l <"${BUILD_LOG}") + 1))
  pass_lost_count=$(wc -l <"${LOST_BUILDERS_FILE}")
  pass_joined_count=$(wc -l <"${JOINED_BUILDERS_FILE}")
  # Every build-remote hook still listing a dead machine spends a full ssh connect timeout on it while nix waits synchronously, freezing the whole build: run 38134424160 lost 157 of its 207 build minutes that way.
  if [[ -s "${MACHINES_FILE}" || -s "${PENDING_MACHINES_FILE}" ]]; then
    ci_wait_until "${budget}" "${BUILDER_PROBE_SECONDS}" 'the build pass to end' fleet_round &
    watcher=$!
  fi

  set +e
  BUILD_SYSTEMS="${build_systems}" TARGETS_FILE="${TARGETS_FILE}" timeout --signal=INT --kill-after=5m "${budget}s" \
    nix build \
    --impure \
    --file "${BUILD_FILE}" \
    --no-link \
    --no-write-lock-file \
    --print-build-logs \
    --print-out-paths \
    --max-jobs 0 \
    --max-silent-time "${MAX_SILENT_SECONDS}" \
    --keep-going \
    2> >(tee -a "${BUILD_LOG}" >&2) |
    while IFS= read -r path; do
      # shellcheck disable=SC2016  # backticks are markdown for the step summary
      printf -- '- `%s`\n' "${path}"
    done >>"${GITHUB_STEP_SUMMARY}"
  status=$?
  set -e

  if [[ -n "${watcher}" ]]; then
    kill "${watcher}" 2>/dev/null || true
    wait "${watcher}" 2>/dev/null || true
    # A machine can die or finish booting after the watcher's last round; skip on success and terminal timeouts so unreachable pending hosts do not add latency
    if ((status != 0 && status != 124 && status != 137)); then
      reconcile_fleet
    fi
  fi
  return "${status}"
}

line_host() {
  local host="${1%% *}"
  printf '%s\n' "${host##*@}"
}

file_has_system() {
  [[ -s "$1" ]] && awk -v want="$2" '$2 == want { found = 1; exit } END { exit !found }' "$1"
}

unbuilt_systems() {
  local system out
  while IFS=$'\t' read -r system out; do
    nix-store --check-validity "${out}" 2>/dev/null || printf '%s\n' "${system}"
  done < <(jq -r '.[] | [.system, .outputPath] | @tsv' "${TARGETS_FILE}" | sort --unique) |
    sort --unique
}

# Reconcile active and pending builders concurrently, evicting dead hosts and claiming late arrivals
# Nix reschedules a build onto another machine only while dispatching, so a machine that dies fails every derivation in flight on it and the failure cascades up the dependency graph.
# Probing is what names the dead machine: `cannot build on ...` also appears when nix simply falls through to the next machine, and the lines that mark the real event name no host.
reconcile_fleet() {
  local line host i j pending_changed=false
  local active_lines=() active_hosts=() pending_lines=() pending_hosts=()
  local -A is_active_host=()

  if [[ -s "${MACHINES_FILE}" ]]; then
    while IFS= read -r line; do
      [[ -n "${line}" ]] || continue
      host="$(line_host "${line}")"
      active_lines+=("${line}")
      active_hosts+=("${host}")
      is_active_host["${host}"]=1
    done <"${MACHINES_FILE}"
  fi

  if [[ -s "${PENDING_MACHINES_FILE}" ]]; then
    while IFS= read -r line; do
      [[ -n "${line}" ]] || continue
      host="$(line_host "${line}")"
      if [[ -n "${is_active_host["${host}"]:-}" || -e "${EVICTED_BUILDERS_DIR}/${host}" ]]; then
        pending_changed=true
        continue
      fi
      pending_lines+=("${line}")
      pending_hosts+=("${host}")
    done <"${PENDING_MACHINES_FILE}"
  fi

  if ((${#active_lines[@]} == 0 && ${#pending_lines[@]} == 0)) && [[ "${pending_changed}" != true ]]; then
    return 0
  fi

  local round_dir pids=()
  round_dir="$(mktemp -d "${PROBE_WORK_DIR}/round.XXXXXX")"

  for i in "${!active_lines[@]}"; do
    host="${active_hosts[i]}"
    # One failed probe is no proof: run 38400088434 evicted a builder whose `true` had just completed on its side. ssh's stderr stays in the log so the next such failure explains itself.
    (
      if ci_wait_until "${BUILDER_PROBE_SECONDS}" 5 "builder ${host}" ci_ssh -t "${BUILDER_PROBE_SECONDS}" "${host}" true; then
        touch "${round_dir}/kept.${i}"
      fi
    ) &
    pids+=("$!")
  done

  for j in "${!pending_lines[@]}"; do
    host="${pending_hosts[j]}"
    (
      if ci_ssh -t 15 "${host}" 'touch /tmp/builder_claimed' 2>/dev/null; then
        [[ -d "${CLAIMED_BUILDERS_DIR}" ]] && touch "${CLAIMED_BUILDERS_DIR}/${host}"
        touch "${round_dir}/joined.${j}"
      fi
    ) &
    pids+=("$!")
  done

  if ((${#pids[@]} > 0)); then
    ci_wait_all "${pids[@]}" || true
  fi

  local kept=() lost=() joined_lines=() joined_hosts=() still_pending=()
  for i in "${!active_lines[@]}"; do
    if [[ -e "${round_dir}/kept.${i}" ]]; then
      kept+=("${active_lines[i]}")
    else
      lost+=("${active_hosts[i]}")
    fi
  done

  for j in "${!pending_lines[@]}"; do
    if [[ -e "${round_dir}/joined.${j}" ]]; then
      joined_lines+=("${pending_lines[j]}")
      joined_hosts+=("${pending_hosts[j]}")
    else
      still_pending+=("${pending_lines[j]}")
    fi
  done

  rm -rf "${round_dir}"

  if ((${#lost[@]} > 0)); then
    for host in "${lost[@]}"; do
      [[ -d "${EVICTED_BUILDERS_DIR}" ]] && touch "${EVICTED_BUILDERS_DIR}/${host}"
    done
    printf '%s\n' "${lost[@]}" >>"${LOST_BUILDERS_FILE}"
    warn "Evicted ${#lost[@]} unreachable builder(s): ${lost[*]}"
  fi

  if ((${#joined_hosts[@]} > 0)); then
    printf '%s\n' "${joined_hosts[@]}" >>"${JOINED_BUILDERS_FILE}"
    notice "Claimed late builder(s) mid-build: ${joined_hosts[*]}"
  fi

  # Swap atomically without restarting nix-daemon: restarting kills in-flight builds, and the next build-remote hook spawn reads the updated file
  if ((${#lost[@]} > 0 || ${#joined_lines[@]} > 0)); then
    local next_machines=("${kept[@]}" "${joined_lines[@]}")
    if ((${#next_machines[@]} > 0)); then
      printf '%s\n' "${next_machines[@]}" | sudo tee "${MACHINES_FILE}.new" >/dev/null
    else
      sudo tee "${MACHINES_FILE}.new" </dev/null
    fi
    sudo mv "${MACHINES_FILE}.new" "${MACHINES_FILE}"
  fi

  if ((${#joined_lines[@]} > 0)) || [[ "${pending_changed}" == true ]]; then
    if ((${#still_pending[@]} > 0)); then
      printf '%s\n' "${still_pending[@]}" >"${PENDING_MACHINES_FILE}.new"
    else
      : >"${PENDING_MACHINES_FILE}.new"
    fi
    mv "${PENDING_MACHINES_FILE}.new" "${PENDING_MACHINES_FILE}"
  fi

  if ((${#lost[@]} > 0)); then
    local system
    while IFS= read -r system; do
      if ! file_has_system "${MACHINES_FILE}" "${system}"; then
        if file_has_system "${PENDING_MACHINES_FILE}" "${system}"; then
          warn "No active builder left for ${system}; waiting on pending builder(s) before retry."
        else
          warn "No builder left for ${system}; its targets cannot be retried."
        fi
      fi
    done < <(jq -r '.[]' <<<"${build_systems}")
  fi
}

# One round of the in-pass watcher; never returns 0, so ci_wait_until only supplies the loop and its deadline.
# shellcheck disable=SC2329  # run_build hands it to ci_wait_until
fleet_round() {
  reconcile_fleet
  return 1
}

has_pending_unbuilt_system() {
  local sys
  for sys in "${needed_systems[@]}"; do
    if ! file_has_system "${MACHINES_FILE}" "${sys}" && file_has_system "${PENDING_MACHINES_FILE}" "${sys}"; then
      return 0
    fi
  done
  return 1
}

# Wait until no unbuilt target system is both missing from MACHINES_FILE and still present in PENDING_MACHINES_FILE
# shellcheck disable=SC2329  # retry loop hands it to ci_wait_until
pending_unbuilt_covered() {
  reconcile_fleet
  ! has_pending_unbuilt_system
}

# Whether a builder or substituter link dropped during the last pass without costing a builder
# A drop while an output is being copied home is swallowed by build-remote under --keep-going, and nix then aborts the whole pass with `some outputs are unexpectedly invalid`.
# A substituter drop can fail its substitution outright: after the last byte, nix resumes with a range the cache cannot serve (run 44359548996)
# Build output always carries its derivation's name as a prefix, so only nix itself prints these lines.
link_dropped() {
  awk -v from="${pass_log_line}" 'NR >= from && !/^[^ ]+> / && /Broken pipe|Nix daemon disconnected unexpectedly|some outputs are unexpectedly invalid|some substitutes for the outputs of derivation/ { found = 1; exit } END { exit !found }' "${BUILD_LOG}"
}

printf '### Built outputs\n\n' >>"${GITHUB_STEP_SUMMARY}"

build_status=0
run_build || build_status=$?

# A timeout is a budget problem, not a connectivity one, so it is never retried.
# Nor is a pass that lost no builder and dropped no link: that is a broken package, and building it again would only fail the same way.
# A lost builder retries for as long as any survive, since each pass rebuilds only what the dead ones took down: run 38149666670 gave up after one retry with two darwin builders still alive.
link_retries=1
while ((build_status != 0 && build_status != 124 && build_status != 137)) && [[ -s "${MACHINES_FILE}" || -s "${PENDING_MACHINES_FILE}" ]]; do
  readarray -t needed_systems < <(unbuilt_systems)
  has_covered_system=false
  if ((${#needed_systems[@]} > 0)); then
    for sys in "${needed_systems[@]}"; do
      if file_has_system "${MACHINES_FILE}" "${sys}"; then
        has_covered_system=true
        break
      fi
    done
  fi
  should_wait_pending=false
  if ((${#needed_systems[@]} > 0)) && [[ "${has_covered_system}" != true ]] && has_pending_unbuilt_system; then
    should_wait_pending=true
  fi

  if (($(wc -l <"${LOST_BUILDERS_FILE}") == pass_lost_count && $(wc -l <"${JOINED_BUILDERS_FILE}") == pass_joined_count)) && [[ "${should_wait_pending}" != true ]]; then
    if ((link_retries == 0)) || ! link_dropped; then
      break
    fi
    link_retries=0
    warn 'A builder or substituter link dropped mid-build, though every builder answers again.'
  fi

  if ((${#needed_systems[@]} > 0)); then
    if [[ "${should_wait_pending}" == true ]]; then
      wait_budget=$((deadline - SECONDS))
      ((wait_budget > 600)) && wait_budget=600
      if ((wait_budget > 0)); then
        notice "Waiting up to ${wait_budget}s for a pending builder covering unbuilt target system(s)."
        ci_wait_until "${wait_budget}" 10 'a pending builder for unbuilt targets' pending_unbuilt_covered || true
      fi
      has_covered_system=false
      for sys in "${needed_systems[@]}"; do
        if file_has_system "${MACHINES_FILE}" "${sys}"; then
          has_covered_system=true
          break
        fi
      done
    fi
    if [[ "${has_covered_system}" != true ]]; then
      warn 'No builders remain for any unbuilt target system.'
      break
    fi
  elif [[ ! -s "${MACHINES_FILE}" ]]; then
    break
  fi
  notice 'Retrying the build; everything already realised is a no-op.'
  printf '\nRetried the build.\n' >>"${GITHUB_STEP_SUMMARY}"
  build_status=0
  run_build || build_status=$?
done

if [[ -s "${JOINED_BUILDERS_FILE}" ]]; then
  sort --unique -o "${JOINED_BUILDERS_FILE}" "${JOINED_BUILDERS_FILE}"
  {
    printf '\n### Builders joined mid-build\n\n'
    while IFS= read -r host; do
      # shellcheck disable=SC2016  # backticks are markdown for the step summary
      printf -- '- `%s`\n' "${host}"
    done <"${JOINED_BUILDERS_FILE}"
  } >>"${GITHUB_STEP_SUMMARY}"
  notice "Joined $(wc -l <"${JOINED_BUILDERS_FILE}") late builder(s): $(paste -sd' ' - <"${JOINED_BUILDERS_FILE}")"
fi

if [[ -s "${LOST_BUILDERS_FILE}" ]]; then
  sort --unique -o "${LOST_BUILDERS_FILE}" "${LOST_BUILDERS_FILE}"
  {
    printf '\n### Builders lost mid-build\n\n'
    while IFS= read -r host; do
      # shellcheck disable=SC2016  # backticks are markdown for the step summary
      printf -- '- `%s`\n' "${host}"
    done <"${LOST_BUILDERS_FILE}"
  } >>"${GITHUB_STEP_SUMMARY}"
  warn "Lost $(wc -l <"${LOST_BUILDERS_FILE}") builder(s): $(paste -sd' ' - <"${LOST_BUILDERS_FILE}")"
fi

if ((build_status == 124 || build_status == 137)); then
  timeout_message="The distributed build exceeded its ${BUILD_TIMEOUT_MINUTES}-minute budget; publishing whatever finished."
  fail "${timeout_message}"
  printf '%s\n' "${timeout_message}" >>"${BUILD_LOG}"
fi

# `nix build` prints out-paths only when the whole invocation succeeds, so with --keep-going one failure would hide every other realised output from the flush. Re-derive them from the local store, and name the ones still missing — otherwise a failure is only findable by reading the whole build log.
: >"${BUILT_OUTPUTS_FILE}"
: >"${FAILED_TARGETS_FILE}"
while IFS=$'\t' read -r name out; do
  if nix-store --check-validity "${out}" 2>/dev/null; then
    printf '%s\n' "${out}" >>"${BUILT_OUTPUTS_FILE}"
  else
    printf '%s\n' "${name}" >>"${FAILED_TARGETS_FILE}"
  fi
done < <(jq -r '.[] | [.name, .outputPath] | @tsv' "${TARGETS_FILE}" | sort --unique)

if [[ -s "${FAILED_TARGETS_FILE}" ]]; then
  sort --unique -o "${FAILED_TARGETS_FILE}" "${FAILED_TARGETS_FILE}"
  {
    printf '\n### Failed targets\n\n'
    while IFS= read -r name; do
      # shellcheck disable=SC2016  # backticks are markdown for the step summary
      printf -- '- `%s`\n' "${name}"
    done <"${FAILED_TARGETS_FILE}"
  } >>"${GITHUB_STEP_SUMMARY}"
  fail "$(wc -l <"${FAILED_TARGETS_FILE}") target(s) failed: $(paste -sd' ' - <"${FAILED_TARGETS_FILE}")"
fi

exit "${build_status}"
