#!/bin/bash
#
# ============================================================================
#  Microsoft Defender for Endpoint (MDE) - Intune Linux onboarding script
# ============================================================================
#  What it does:
#    1. Skips everything if the device is ALREADY onboarded (idempotent).
#    2. Downloads Microsoft's mde_installer.sh to a fixed location.
#    3. Writes the customer onboarding blob (the .py) to disk.
#    4. Runs:  sudo ./mde_installer.sh -i -s -o <path-to-onboarding.py>
#         -i / --install   install the product
#         -s / --verbose   verbose output
#         -o / --onboard   onboard using the given onboarding script
#    5. Verifies onboarding, logs everything, and removes the sensitive .py.
#
#  Deploy in Intune as a "Custom script" for Linux. Intune runs these as root.
#  Exit 0 = success (or already onboarded). Non-zero = failure (surfaced in Intune).
#
#  ---------------------------------------------------------------------------
#  PER-CUSTOMER CHANGES: edit ONLY two things when reusing for another tenant:
#    (A) EXPECTED_ORG_ID   in the CONFIGURATION block below
#    (B) the onboarding blob inside the clearly-marked BEGIN/END section
#        further down (function write_onboard_py).
#  Both must belong to the SAME tenant.
#  ---------------------------------------------------------------------------
# ============================================================================

set -uo pipefail

# ============================================================================
# CONFIGURATION
# ============================================================================
INSTALLER_URL="https://raw.githubusercontent.com/microsoft/mdatp-xplat/master/linux/installation/mde_installer.sh"
WORKDIR="/opt/mde-onboarding"
INSTALLER_PATH="${WORKDIR}/mde_installer.sh"
ONBOARD_PY="${WORKDIR}/MicrosoftDefenderATPOnboardingLinuxServer.py"
LOG_FILE="/var/log/mde_intune_onboard.log"

# Idempotency check: expected tenant/org id. This MUST match the orgId inside
# the onboarding blob below. Leave empty ("") to accept ANY tenant.
EXPECTED_ORG_ID=""

# Cleanup behaviour
REMOVE_ONBOARD_PY="true"    # always remove the sensitive .py when the run ends
REMOVE_INSTALLER="true"     # remove installer script after a successful onboard

# Max seconds to wait for 'mdatp health' to report onboarded after install
ONBOARD_WAIT_SECS=90

# ============================================================================
# LOGGING
# ============================================================================
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
touch "$LOG_FILE" 2>/dev/null || true
chmod 600 "$LOG_FILE" 2>/dev/null || true

log() {
    # $1 = level, rest = message
    local level="$1"; shift
    printf '%s [%s] %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$level" "$*" | tee -a "$LOG_FILE"
}

die() {
    log "ERROR" "$*"
    exit 1
}

# ============================================================================
# ROOT / SUDO
# ============================================================================
if [ "$(id -u)" -eq 0 ]; then
    SUDO=""
elif command -v sudo >/dev/null 2>&1; then
    SUDO="sudo"
else
    die "This script must run as root (Intune runs Linux scripts as root)."
fi

# ============================================================================
# HELPERS
# ============================================================================
mde_field() {
    # Read a single field from 'mdatp health', stripped of quotes/whitespace.
    command -v mdatp >/dev/null 2>&1 || return 1
    mdatp health --field "$1" 2>/dev/null | tr -d '"[:space:]'
}

is_onboarded() {
    # Return 0 only if mdatp is installed, licensed, and (optionally) matches org.
    command -v mdatp >/dev/null 2>&1 || return 1
    local licensed org
    licensed="$(mde_field licensed || true)"
    org="$(mde_field org_id || true)"

    [ "$licensed" = "true" ] || return 1
    [ -n "$org" ] && [ "$org" != "null" ] || return 1

    if [ -n "$EXPECTED_ORG_ID" ] && [ "$org" != "$EXPECTED_ORG_ID" ]; then
        log "WARN" "Device onboarded to org '$org' but expected '$EXPECTED_ORG_ID' - will re-onboard."
        return 1
    fi
    return 0
}

remove_onboard_py() {
    [ -f "$ONBOARD_PY" ] || return 0
    if command -v shred >/dev/null 2>&1; then
        shred -u "$ONBOARD_PY" 2>/dev/null || rm -f "$ONBOARD_PY"
    else
        rm -f "$ONBOARD_PY"
    fi
    log "INFO" "Removed onboarding blob: $ONBOARD_PY"
}

# Guarantee the sensitive .py never lingers, even on unexpected exit.
if [ "$REMOVE_ONBOARD_PY" = "true" ]; then
    trap 'remove_onboard_py' EXIT
fi

download_installer() {
    mkdir -p "$WORKDIR"
    local tries=3 i=1
    while [ "$i" -le "$tries" ]; do
        log "INFO" "Downloading installer (attempt ${i}/${tries}) from ${INSTALLER_URL}"
        if command -v curl >/dev/null 2>&1; then
            curl -fsSL --retry 3 -o "$INSTALLER_PATH" "$INSTALLER_URL" && break
        elif command -v wget >/dev/null 2>&1; then
            wget -q -O "$INSTALLER_PATH" "$INSTALLER_URL" && break
        else
            die "Neither curl nor wget is available to download the installer."
        fi
        i=$((i + 1))
        sleep 5
    done
    [ -s "$INSTALLER_PATH" ] || die "Installer download failed or file is empty: $INSTALLER_PATH"
    chmod +x "$INSTALLER_PATH"
    log "INFO" "Installer saved to $INSTALLER_PATH"
}

reconcile_microsoft_repo() {
    # Fixes the apt error:
    #   "Conflicting values set for option Signed-By regarding source
    #    https://packages.microsoft.com/... : <keyringA> != <keyringB>"
    # which occurs when the SAME Microsoft repo (same URI + suite) is declared in
    # more than one enabled apt source with DIFFERENT signed-by keyrings (e.g. a
    # pre-existing repo from VS Code/Edge/packages-microsoft-prod plus the one
    # mde_installer adds).
    #
    # Fix strategy: keep exactly ONE enabled source line per Microsoft repo and
    # REMOVE the duplicate(s). The keeper is the entry whose signed-by keyring
    # actually exists on disk. Duplicate lines are disabled (commented out); a
    # source file left with no enabled entries is deleted entirely. Every file
    # touched is backed up first (*.mdebak.<timestamp>).
    #
    # Idempotent: does nothing when 0 or 1 Microsoft source line is present.
    # Note: handles the one-line "deb [..] <uri> <suite> ..." format (the format
    # that triggers this error). It does not rewrite deb822 ".sources" files.

    # Only inspect the files apt actually reads: /etc/apt/sources.list and
    # /etc/apt/sources.list.d/*.list. Backups written below end in
    # ".mdebak.<timestamp>" (not ".list"), so they are ignored here and by apt,
    # which keeps this routine idempotent.
    local candidates="" c
    [ -f /etc/apt/sources.list ] && candidates="/etc/apt/sources.list"
    for c in /etc/apt/sources.list.d/*.list; do
        [ -f "$c" ] && candidates="$candidates $c"
    done
    [ -n "$candidates" ] || return 0

    local files=""
    for c in $candidates; do
        grep -qE '^[[:space:]]*deb[[:space:]].*packages\.microsoft\.com' "$c" 2>/dev/null \
            && files="$files $c"
    done
    files="${files# }"
    [ -n "$files" ] || return 0

    # Inventory every enabled Microsoft deb line as: file<TAB>lineno<TAB>uri<TAB>suite<TAB>keyring
    local tmp; tmp="$(mktemp)"
    local f line ln rest uri suite keyring
    for f in $files; do
        ln=0
        while IFS= read -r line; do
            ln=$((ln + 1))
            case "$line" in \#*) continue ;; esac
            printf '%s' "$line" | grep -qE '^[[:space:]]*deb[[:space:]].*packages\.microsoft\.com' || continue
            rest="$(printf '%s' "$line" | sed -E 's/^[[:space:]]*deb[[:space:]]+(\[[^]]*\][[:space:]]+)?//')"
            uri="$(printf '%s' "$rest" | awk '{print $1}')"
            suite="$(printf '%s' "$rest" | awk '{print $2}')"
            keyring="$(printf '%s' "$line" | grep -oE 'signed-by=[^]" ]+' | sed 's/signed-by=//' | head -n1)"
            printf '%s\t%s\t%s\t%s\t%s\n' "$f" "$ln" "$uri" "$suite" "${keyring:-none}" >> "$tmp"
        done < "$f"
    done

    local total; total=$(grep -c . "$tmp" 2>/dev/null || echo 0)
    if [ "${total:-0}" -le 1 ]; then
        rm -f "$tmp"; return 0                      # nothing to reconcile
    fi

    log "WARN" "Found $total enabled Microsoft apt source entries; removing duplicates."
    local ts; ts="$(date +%Y%m%d%H%M%S)"

    # Process each distinct repo (uri + suite) group.
    awk -F'\t' '{print $3"\t"$4}' "$tmp" | sort -u | while IFS=$'\t' read -r g_uri g_suite; do
        [ -n "$g_uri" ] || continue
        local grp n keeper
        grp=$(awk -F'\t' -v u="$g_uri" -v s="$g_suite" '$3==u && $4==s' "$tmp")
        n=$(printf '%s\n' "$grp" | grep -c .)
        [ "$n" -le 1 ] && continue                  # this repo has no duplicate

        # Keeper = first entry whose keyring exists on disk; else the first entry.
        keeper=""
        while IFS=$'\t' read -r k_file k_ln k_uri k_suite k_key; do
            [ -n "$k_file" ] || continue
            if [ -f "$k_key" ]; then keeper="${k_file}:${k_ln}"; break; fi
        done <<EOF
$grp
EOF
        [ -n "$keeper" ] || keeper=$(printf '%s\n' "$grp" | head -n1 | awk -F'\t' '{print $1":"$2}')
        log "INFO" "Repo '$g_uri $g_suite': keeping $keeper, removing $((n - 1)) duplicate(s)."

        # Disable every non-keeper line (prepend a comment marker), after backup.
        printf '%s\n' "$grp" | while IFS=$'\t' read -r r_file r_ln r_uri r_suite r_key; do
            [ -n "$r_file" ] || continue
            [ "${r_file}:${r_ln}" = "$keeper" ] && continue
            [ -f "${r_file}.mdebak.${ts}" ] || cp -a "$r_file" "${r_file}.mdebak.${ts}"
            sed -i "${r_ln}s|^|# [removed by mde-onboard: duplicate MS repo] |" "$r_file"
            log "INFO" "Removed duplicate entry at ${r_file}:${r_ln} (keyring=${r_key})."
        done
    done
    rm -f "$tmp"

    # Delete any source file that no longer has an enabled 'deb' line at all.
    for f in $files; do
        if ! grep -qE '^[[:space:]]*deb[[:space:]]' "$f" 2>/dev/null; then
            [ -f "${f}.mdebak.${ts}" ] || cp -a "$f" "${f}.mdebak.${ts}" 2>/dev/null
            rm -f "$f" && log "INFO" "Deleted now-empty source file $f (backup retained)."
        fi
    done

    log "INFO" "Microsoft apt duplicate removal complete."
}

# ============================================================================
# >>>>>>>>>>>>>>>>>>>  BEGIN CUSTOMER ONBOARDING BLOB  <<<<<<<<<<<<<<<<<<<<<<<<
# ----------------------------------------------------------------------------
# Replace the ENTIRE contents between the two 'ONBOARDING_PY_EOF' markers with
# the customer's own MicrosoftDefenderATPOnboardingLinuxServer.py (downloaded
# from the Microsoft Defender portal: Settings > Endpoints > Onboarding >
# Linux Server). Keep the quoted 'ONBOARDING_PY_EOF' delimiter exactly as-is
# so the blob is written verbatim (no shell expansion of $, quotes, or
# backslashes). Also update EXPECTED_ORG_ID above to match this blob's orgId.
# ============================================================================
write_onboard_py() {
    mkdir -p "$WORKDIR"
    cat > "$ONBOARD_PY" <<'ONBOARDING_PY_EOF'
# ============================================================================
# Customer onboarding blob for Microsoft Defender for Endpoint (MDE)
# ===========================================================================
ONBOARDING_PY_EOF

    chmod 600 "$ONBOARD_PY"
    log "INFO" "Wrote onboarding blob to $ONBOARD_PY (perm 600)."
}
# ============================================================================
# >>>>>>>>>>>>>>>>>>>>  END CUSTOMER ONBOARDING BLOB  <<<<<<<<<<<<<<<<<<<<<<<<<
# ============================================================================

run_installer() {
    log "INFO" "Running: ${SUDO:+sudo }./mde_installer.sh -i -s -o \"$ONBOARD_PY\""
    ( cd "$WORKDIR" && $SUDO ./mde_installer.sh -i -s -o "$ONBOARD_PY" ) 2>&1 | tee -a "$LOG_FILE"
    return "${PIPESTATUS[0]}"
}

wait_for_onboard() {
    local waited=0
    while [ "$waited" -lt "$ONBOARD_WAIT_SECS" ]; do
        if is_onboarded; then
            return 0
        fi
        sleep 5
        waited=$((waited + 5))
    done
    is_onboarded
}

# ============================================================================
# MAIN
# ============================================================================
log "INFO" "===== MDE Intune onboarding run started (host=$(hostname)) ====="

# 1) Idempotency: already onboarded -> do nothing.
if is_onboarded; then
    log "INFO" "Device already onboarded (org_id=$(mde_field org_id), licensed=true). Skipping install/onboard."
    log "INFO" "===== Completed (no-op) ====="
    exit 0
fi

# 2) Download installer + 3) write onboarding blob.
download_installer
write_onboard_py

# 3b) Reconcile any conflicting Microsoft apt repo keyrings (prevents the
#     "Conflicting values set for option Signed-By" / exit code 100 failure).
reconcile_microsoft_repo || log "WARN" "Repo reconciliation reported an issue; continuing to installer."

# 4) Install + onboard.
if run_installer; then
    log "INFO" "Installer completed. Verifying onboarding status..."
else
    log "WARN" "Installer returned a non-zero exit code. Verifying onboarding status anyway..."
fi

# 5) Verify, then clean up.
if wait_for_onboard; then
    log "INFO" "MDE successfully onboarded (org_id=$(mde_field org_id))."
    if [ "$REMOVE_INSTALLER" = "true" ] && [ -f "$INSTALLER_PATH" ]; then
        rm -f "$INSTALLER_PATH"
        log "INFO" "Removed installer: $INSTALLER_PATH"
    fi
    # onboarding .py removed by EXIT trap
    log "INFO" "===== Completed successfully ====="
    exit 0
else
    log "ERROR" "MDE onboarding could not be verified within ${ONBOARD_WAIT_SECS}s. Installer left at $INSTALLER_PATH for troubleshooting; see $LOG_FILE."
    # onboarding .py still removed by EXIT trap (it is regenerated on the next run)
    exit 1
fi