# shellcheck shell=bash
# shellcheck disable=SC2034
MACHINES_FILE=/etc/nix/machines
FLEET_DIR=/tmp/nix-fleet
PENDING_MACHINES_FILE="${FLEET_DIR}/pending-machines"
CLAIMED_BUILDERS_DIR="${FLEET_DIR}/claimed"
EVICTED_BUILDERS_DIR="${FLEET_DIR}/evicted"
