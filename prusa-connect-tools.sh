#!/usr/bin/env bash
# =============================================================================
#  Prusa Connect Local – LXC tools
#  Version: 1.1.0
#  Author:  JFFK (github.com/dzeykop)
#  Fork:    https://github.com/nrahbek/proxmox-prusa-connect-lxc
#
#  Start menu:
#   1) Check for updates – compares versions, installs only after your
#      confirmation, takes a snapshot first and rolls back automatically
#      if the update fails
#   2) Show setup code   – shows the web address and the current one-time
#      setup code (only needed until the setup wizard is finished)
#
#  Run on the Proxmox host as root:
#    bash -c "$(curl -fsSL https://raw.githubusercontent.com/nrahbek/proxmox-prusa-connect-lxc/main/prusa-connect-tools.sh)"
# =============================================================================

set -Eeuo pipefail

SCRIPT_VERSION="1.1.0"
APP_NAME="Prusa Connect Local"
GH_REPO="prusa3d/prusa-connect"
ASSET_NAME="prusa_connect_amd64"
APP_DIR="/opt/prusa-connect"
APP_USER="prusa-connect"
APP_PORT="8080"
SNAP_PREFIX="pre_update_"
TITLE="Prusa Connect Local Tools v${SCRIPT_VERSION}"

TMP_DIR="$(mktemp -d)"
CTID=""
CT_NAME=""
SNAP_NAME=""
UPDATE_STARTED=0
UPDATE_OK=0
STEP=0
TOTAL_STEPS=5
LAST_SECS=0

# ---------- output helpers ----------------------------------------------------
GN="\e[32m"; YW="\e[33m"; RD="\e[31m"; BL="\e[36m"; CL="\e[0m"; BD="\e[1m"
msg_info() { echo -e " ${BL}[INFO]${CL} $*"; }
msg_ok()   { echo -e " ${GN}[ OK ]${CL} $*"; }
msg_warn() { echo -e " ${YW}[WARN]${CL} $*"; }
msg_err()  { echo -e " ${RD}[FAIL]${CL} $*" >&2; }
die()      { msg_err "$*"; echo; exit 1; }

step() {
  STEP=$((STEP + 1))
  echo
  echo -e "${BD}[${STEP}/${TOTAL_STEPS}] $*${CL}"
}

# Runs a command in the background with a spinner and elapsed seconds.
# Output goes to $TMP_DIR/out; text in $TMP_DIR/progress is shown live.
# Returns the exit code of the command and sets LAST_SECS.
spin() {
  local msg="$1"; shift
  local sp='|/-\' i=0 start=$SECONDS rc=0 extra
  : > "$TMP_DIR/progress"
  "$@" > "$TMP_DIR/out" 2>&1 &
  local pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    extra=$(cat "$TMP_DIR/progress" 2>/dev/null || true)
    printf "\r ${BL}[ %s ]${CL} %s%s ... %ds \e[K" "${sp:i++%4:1}" "$msg" "${extra:+ $extra}" $((SECONDS - start))
    sleep 0.2
  done
  wait "$pid" || rc=$?
  printf "\r\e[K"
  LAST_SECS=$((SECONDS - start))
  return $rc
}

# Like spin, but prints OK / FAIL (with the last output lines) itself
run_spin() {
  local msg="$1"; shift
  if spin "$msg" "$@"; then
    msg_ok "$msg (${LAST_SECS}s)"
  else
    msg_err "$msg failed – last output:"
    tail -n 20 "$TMP_DIR/out" >&2
    return 1
  fi
}

show_wait() { printf "\r ${BL}[WAIT]${CL} %s ... %ds / max %ds \e[K" "$1" "$2" "$3"; }

# Puts the container back to the state before the update
rollback() {
  echo
  if [[ -n "$SNAP_NAME" ]]; then
    msg_warn "[ROLLBACK] Restoring snapshot '${SNAP_NAME}'..."
    pct stop "$CTID" >/dev/null 2>&1 || true
    if pct rollback "$CTID" "$SNAP_NAME" >/dev/null 2>&1 && pct start "$CTID" >/dev/null 2>&1; then
      msg_ok "[ROLLBACK] Container ${CTID} is back on the old version"
    else
      msg_err "[ROLLBACK] Automatic rollback failed – do it in Proxmox: Container ${CTID} → Snapshots → ${SNAP_NAME} → Rollback"
    fi
  else
    msg_warn "[ROLLBACK] Restoring the old program file..."
    if pct exec "$CTID" -- bash -c "systemctl stop prusa-connect; cp -a ${APP_DIR}/prusa_connect.bak ${APP_DIR}/prusa_connect && cp -a ${APP_DIR}/VERSION.bak ${APP_DIR}/VERSION && systemctl start prusa-connect" >/dev/null 2>&1; then
      msg_ok "[ROLLBACK] Old version restored"
    else
      msg_err "[ROLLBACK] Restore failed – check: pct exec ${CTID} -- ls -l ${APP_DIR}"
    fi
  fi
}

cleanup() {
  local rc=$?
  rm -rf "$TMP_DIR"
  if [[ $rc -ne 0 && $UPDATE_STARTED -eq 1 && $UPDATE_OK -eq 0 ]]; then
    rollback
  fi
}
trap cleanup EXIT
trap 'msg_err "Error in line $LINENO: $BASH_COMMAND"' ERR

cancelled() { echo; msg_warn "Cancelled by user – nothing was changed."; exit 0; }

# =============================================================================
#  Shared: pick a container and check it
# =============================================================================

# Writes "id|status|name" per LXC container; progress "N/TOTAL (ID x)"
scan_containers() {
  local -a lines
  local total n=0 line id status name
  mapfile -t lines < <(pct list | awk 'NR>1 {print $1, $2}')
  total=${#lines[@]}
  for line in "${lines[@]}"; do
    read -r id status <<<"$line"
    n=$((n + 1))
    echo "${n}/${total} (ID ${id})" > "$TMP_DIR/progress"
    name=$(pct config "$id" 2>/dev/null | awk '/^hostname:/ {print $2}')
    echo "${id}|${status}|${name:-unknown}"
  done
}

# Shows all LXC containers in a menu, recommends the Prusa Connect one
# and checks that it is running, has Prusa Connect and the service is active.
# Sets CTID and CT_NAME.
select_container() {
  local prompt="$1"
  local -a containers menu default_args
  local entry id status name lname score best_id="" best_score=0 i st

  spin "Reading container" scan_containers || die "Could not read the container list."
  mapfile -t containers < "$TMP_DIR/out"
  (( ${#containers[@]} )) || die "No LXC containers found on this host."
  msg_ok "Found ${#containers[@]} container(s) (${LAST_SECS}s)"

  menu=()
  for entry in "${containers[@]}"; do
    IFS='|' read -r id status name <<<"$entry"
    lname="${name,,}"
    # recommendation: "prusa" counts most, then "connect", then "local"
    score=0
    [[ "$lname" == *prusa*   ]] && score=$((score + 3))
    [[ "$lname" == *connect* ]] && score=$((score + 2))
    [[ "$lname" == *local*   ]] && score=$((score + 1))
    [[ "$status" == "running" ]] && (( score > 0 )) && score=$((score + 1))
    if (( score > best_score )); then best_score=$score; best_id=$id; fi
    menu+=("$id" "${name}  (${status})")
  done

  default_args=()
  if [[ -n "$best_id" ]]; then
    for ((i = 0; i < ${#menu[@]}; i += 2)); do
      [[ "${menu[i]}" == "$best_id" ]] && menu[i+1]="${menu[i+1]}  <- recommended"
    done
    default_args=(--default-item "$best_id")
    prompt="${prompt}\n\nRecommended: ${best_id} – just press Enter to confirm."
  fi

  CTID=$(whiptail --title "$TITLE" "${default_args[@]}" --menu "$prompt" 18 70 8 \
    "${menu[@]}" 3>&1 1>&2 2>&3) || cancelled
  for entry in "${containers[@]}"; do
    IFS='|' read -r id status name <<<"$entry"
    [[ "$id" == "$CTID" ]] && CT_NAME="$name"
  done
  msg_ok "Selected container ${CTID} (${CT_NAME:-unknown})"

  # --- checks ---
  spin "Checking container status" pct status "$CTID" || true
  st=$(awk '{print $2}' "$TMP_DIR/out")
  if [[ "$st" != "running" ]]; then
    die "Container ${CTID} is not running (status: ${st:-unknown}).
        Start it with:  pct start ${CTID}
        Then run this script again."
  fi
  msg_ok "Container is running (${LAST_SECS}s)"

  if ! spin "Looking for ${APP_NAME}" pct exec "$CTID" -- test -x "${APP_DIR}/prusa_connect"; then
    die "${APP_NAME} is not installed in container ${CTID} (${APP_DIR}/prusa_connect not found).
        Did you choose the right container?"
  fi
  msg_ok "${APP_NAME} found (${LAST_SECS}s)"

  if ! spin "Checking service prusa-connect" pct exec "$CTID" -- systemctl is-active --quiet prusa-connect; then
    die "The service prusa-connect is not running in container ${CTID}.
        Start it with:  pct exec ${CTID} -- systemctl start prusa-connect
        Then run this script again."
  fi
  msg_ok "Service is running (${LAST_SECS}s)"
}

# Prints "code|ip". Only the log of the CURRENT service run is read –
# codes from earlier runs are invalid. Empty code = wizard is finished.
read_code_and_ip() {
  local inv code="" ip
  inv=$(pct exec "$CTID" -- systemctl show -p InvocationID --value prusa-connect 2>/dev/null || true)
  if [[ -n "$inv" ]]; then
    code=$(pct exec "$CTID" -- journalctl --no-pager -o cat "_SYSTEMD_INVOCATION_ID=${inv}" 2>/dev/null \
      | grep -o 'setup_code=[^ ]*' | tail -n1 | cut -d= -f2- | tr -d '"' || true)
  fi
  ip=$(pct exec "$CTID" -- hostname -I 2>/dev/null | awk '{print $1}')
  echo "${code}|${ip}"
}

# =============================================================================
#  Action 1: show setup code
# =============================================================================
show_setup_code() {
  local code ip
  select_container "Show the setup code of which container?"

  spin "Reading setup code from the log" read_code_and_ip || true
  IFS='|' read -r code ip < "$TMP_DIR/out" || true
  msg_ok "Log read (${LAST_SECS}s)"

  echo
  echo -e "${GN}${BD}==============================================================${CL}"
  echo -e "  Container:   ${CTID} (${CT_NAME:-unknown})"
  echo -e "  Web UI:      ${BD}http://${ip:-<container-ip>}:${APP_PORT}${CL}"
  echo
  if [[ -n "${code:-}" ]]; then
    echo -e "  Setup code:  ${GN}${BD}${code}${CL}"
    echo    "               Works once – a restart of the service prints a new one."
  else
    echo -e "  Setup code:  ${YW}${BD}Setup already finished – no code needed.${CL}"
    echo    "               Log in at the Web UI with your admin account."
  fi
  echo -e "${GN}${BD}==============================================================${CL}"
  echo
  echo "  from JFFK"
}

# Verify the exact manifest bytes with Prusa's Ed25519 key. Key source:
# prusa3d/prusa-connect-homeassistant, custom_components/prusa_connect/const.py
verify_release() {
  local base_url="$1" sum
  local -a fetch=(curl --proto '=https' --proto-redir '=https' -fsSL)
  "${fetch[@]}" "$base_url/SHA256SUMS" -o "$TMP_DIR/SHA256SUMS" || return 1
  "${fetch[@]}" "$base_url/SHA256SUMS.sig" -o "$TMP_DIR/SHA256SUMS.sig" || return 1
  cat > "$TMP_DIR/release-key.pem" <<'KEY'
-----BEGIN PUBLIC KEY-----
MCowBQYDK2VwAyEAa+q3iAUJBOsL/klWGowlRYcaI73uG/TEnMAEzAaszcw=
-----END PUBLIC KEY-----
KEY
  perl -MJSON::PP -MMIME::Base64 -0777 -ne '
    my $s = decode_json($_);
    die "Unexpected release signature format\n" unless $s->{algorithm} eq "ed25519"
      && $s->{key_id} eq "1f91502debf66a6361ff83fff0f3c024"
      && $s->{signature} =~ /\A[A-Za-z0-9+\/]{86}==\z/;
    print decode_base64($s->{signature});' "$TMP_DIR/SHA256SUMS.sig" > "$TMP_DIR/signature" || return 1
  openssl pkeyutl -verify -pubin -inkey "$TMP_DIR/release-key.pem" -rawin \
    -in "$TMP_DIR/SHA256SUMS" -sigfile "$TMP_DIR/signature" || return 1
  sum=$(awk -v name="$ASSET_NAME" 'NF == 2 && $2 == name { print $1 }' "$TMP_DIR/SHA256SUMS")
  [[ "$sum" =~ ^[0-9a-f]{64}$ ]] || return 1
  (cd "$TMP_DIR" && printf '%s  %s\n' "$sum" "$ASSET_NAME" | sha256sum --check --status)
}

# =============================================================================
#  Action 2: check for updates
# =============================================================================
check_updates() {
  local cur_ver new_ver base_url rel_url cur_cmp new_cmp snap_try
  local max start up code ip s
  local -a old_snaps

  msg_info "Checking internet connection..."
  curl -fsS --max-time 10 -o /dev/null https://api.github.com \
    || die "No internet connection (api.github.com not reachable)."
  msg_ok "Internet connection OK"

  select_container "Check which container for updates?"

  # ----- [1] compare versions -----
  step "Comparing versions"
  cur_ver=$(pct exec "$CTID" -- cat "${APP_DIR}/VERSION" 2>/dev/null | tr -d '[:space:]' || true)
  if [[ -z "$cur_ver" ]]; then
    # fallback: version from the start line in the log
    cur_ver=$(pct exec "$CTID" -- journalctl -u prusa-connect --no-pager -o cat 2>/dev/null \
      | grep -o 'msg=starting version=[^ ]*' | tail -n1 | cut -d= -f3 || true)
  fi
  [[ -n "$cur_ver" ]] || die "Could not read the installed version."

  spin "Asking GitHub for the newest release" \
    curl -fsSL "https://api.github.com/repos/${GH_REPO}/releases?per_page=10" -o "$TMP_DIR/releases.json" \
    || die "Could not read releases from GitHub."
  new_ver=$(perl -MJSON::PP -e '
    local $/;
    for my $rel (@{decode_json(<STDIN>)}) {
      next if $rel->{draft};
      if (grep { $_->{name} eq $ARGV[0] } @{$rel->{assets}}) {
        print $rel->{tag_name}; last;
      }
    }' "$ASSET_NAME" < "$TMP_DIR/releases.json")
  [[ "$new_ver" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.-]+)?$ ]] || die "No supported release tag found."
  rel_url="https://github.com/${GH_REPO}/releases/tag/${new_ver}"
  base_url="https://github.com/${GH_REPO}/releases/download/${new_ver}"

  echo -e "  Installed:  ${BD}${cur_ver}${CL}"
  echo -e "  Newest:     ${BD}${new_ver}${CL}"

  if [[ "${cur_ver#v}" == "${new_ver#v}" ]]; then
    echo
    msg_ok "Container ${CTID} is up to date – nothing to do."
    echo; echo "  from JFFK"
    return 0
  fi
  # dpkg understands pre-releases when "-" becomes "~" (0.1.0~beta.2 < 0.1.0)
  cur_cmp="${cur_ver#v}"; new_cmp="${new_ver#v}"
  if ! dpkg --compare-versions "${cur_cmp//-/\~}" lt "${new_cmp//-/\~}"; then
    echo
    msg_ok "Installed version is newer than the newest release – nothing to do."
    echo; echo "  from JFFK"
    return 0
  fi

  whiptail --title "$TITLE" --defaultno --yesno \
"Update available for container ${CTID}:\n
  Installed:  ${cur_ver}
  Newest:     ${new_ver}\n
Release notes:\n${rel_url}\n
Prusa Connect Local is still beta – read the release notes first.\n
Install the update now? (A snapshot is taken first.)" 18 72 || cancelled

  # ----- [2] download + verify -----
  step "Downloading ${new_ver}"
  curl --proto '=https' --proto-redir '=https' -fL --progress-bar "$base_url/$ASSET_NAME" \
    -o "$TMP_DIR/$ASSET_NAME" || die "Download failed."
  verify_release "$base_url" || die "Release signature or binary checksum verification failed. Update stopped."
  msg_ok "Prusa signature and binary checksum verified"

  # ----- [3] snapshot -----
  step "Taking a safety snapshot"
  snap_try="${SNAP_PREFIX}$(date +%Y%m%d_%H%M)"
  if run_spin "Snapshot '${snap_try}'" pct snapshot "$CTID" "$snap_try" \
       --description "Before update ${cur_ver} -> ${new_ver} (prusa-connect-tools.sh)"; then
    SNAP_NAME="$snap_try"
  else
    whiptail --title "$TITLE" --defaultno --yesno \
"A snapshot is not possible on this storage (snapshots need e.g. local-lvm or ZFS).\n\nContinue anyway? Only the old program file is kept as a backup – settings are NOT protected." 13 72 \
      || cancelled
    msg_warn "Continuing without snapshot"
  fi

  # ----- [4] install -----
  step "Installing ${new_ver}"
  UPDATE_STARTED=1   # from here on any error triggers the automatic rollback
  run_spin "Stopping service" pct exec "$CTID" -- systemctl stop prusa-connect
  pct exec "$CTID" -- cp -a "${APP_DIR}/prusa_connect" "${APP_DIR}/prusa_connect.bak"
  printf '%s\n' "$cur_ver" > "$TMP_DIR/VERSION.bak"
  pct push "$CTID" "$TMP_DIR/VERSION.bak" "${APP_DIR}/VERSION.bak" --perms 0644
  msg_ok "Old program file kept as prusa_connect.bak"
  pct push "$CTID" "$TMP_DIR/$ASSET_NAME" "${APP_DIR}/prusa_connect" --perms 0755
  printf '%s\n' "$new_ver" > "$TMP_DIR/VERSION"
  pct push "$CTID" "$TMP_DIR/VERSION" "${APP_DIR}/VERSION" --perms 0644
  pct exec "$CTID" -- chown "${APP_USER}:${APP_USER}" "${APP_DIR}/prusa_connect" "${APP_DIR}/VERSION"
  msg_ok "New program file installed"
  run_spin "Starting service" pct exec "$CTID" -- systemctl start prusa-connect

  # ----- [5] health check -----
  step "Checking that ${APP_NAME} works"
  max=90; start=$SECONDS; up=0
  while (( SECONDS - start < max )); do
    if pct exec "$CTID" -- systemctl is-active --quiet prusa-connect \
       && pct exec "$CTID" -- curl -fs -o /dev/null --max-time 2 "http://127.0.0.1:${APP_PORT}/api/v1/health"; then
      up=1; break
    fi
    show_wait "Waiting for the web interface" $((SECONDS - start)) "$max"
    sleep 3
  done
  printf "\r\e[K"
  (( up )) || die "The new version does not answer on port ${APP_PORT}."
  UPDATE_OK=1
  msg_ok "Web interface answers – update successful"

  # ----- clean up snapshots from EARLIER updates -----
  old_snaps=()
  mapfile -t old_snaps < <(pct listsnapshot "$CTID" 2>/dev/null \
    | grep -o "${SNAP_PREFIX}[0-9_]*" | sort -u | grep -vx "${SNAP_NAME:-none}" || true)
  if (( ${#old_snaps[@]} )); then
    if whiptail --title "$TITLE" --yesno \
"Update successful.\n\nDelete ${#old_snaps[@]} snapshot(s) from EARLIER updates?\n\n$(printf '  %s\n' "${old_snaps[@]}")\n\nThe snapshot of this update (${SNAP_NAME:-none}) is kept, so you can still go back if a problem shows up later." 18 72; then
      for s in "${old_snaps[@]}"; do
        run_spin "Deleting snapshot ${s}" pct delsnapshot "$CTID" "$s" || msg_warn "Could not delete ${s}"
      done
    else
      msg_info "Old snapshots kept"
    fi
  fi

  spin "Reading address" read_code_and_ip || true
  IFS='|' read -r code ip < "$TMP_DIR/out" || true

  echo
  echo -e "${GN}${BD}==============================================================${CL}"
  echo -e "${GN}${BD}  Updated: ${cur_ver}  →  ${new_ver}${CL}"
  echo -e "${GN}${BD}==============================================================${CL}"
  echo -e "  Web UI:      ${BD}http://${ip:-<container-ip>}:${APP_PORT}${CL}"
  echo -e "  Container:   ${CTID} (${CT_NAME:-unknown})"
  [[ -n "$SNAP_NAME" ]] && echo -e "  Snapshot:    ${SNAP_NAME} (Proxmox → Container ${CTID} → Snapshots)"
  [[ -n "${code:-}" ]] && echo -e "  Setup code:  ${GN}${BD}${code}${CL} (wizard not finished yet)"
  echo
  echo "  Something wrong after the update? Go back with:"
  if [[ -n "$SNAP_NAME" ]]; then
    echo "    pct stop ${CTID} && pct rollback ${CTID} ${SNAP_NAME} && pct start ${CTID}"
  else
    echo "    pct exec ${CTID} -- bash -c 'systemctl stop prusa-connect; cp -a ${APP_DIR}/prusa_connect.bak ${APP_DIR}/prusa_connect; systemctl start prusa-connect'"
  fi
  echo
  echo "  from JFFK"
}

# =============================================================================
#  Main
# =============================================================================
clear
echo -e "${BD}${TITLE}${CL}\n"

[[ $EUID -eq 0 ]] || die "Please run this script as root."
command -v pct >/dev/null && command -v pveversion >/dev/null \
  || die "This script must run on a Proxmox VE host."
command -v whiptail >/dev/null || die "whiptail not found."

ACTION=$(whiptail --title "$TITLE" --menu "What do you want to do?" 13 64 2 \
  "update" "Check for updates" \
  "code"   "Show setup code" 3>&1 1>&2 2>&3) || cancelled

case "$ACTION" in
  update) check_updates ;;
  code)   show_setup_code ;;
esac
