#!/usr/bin/env bash
# =============================================================================
# Idempotent ~/.ssh/config management for dev-host provisioning scripts.
# Source this file: source "$(dirname "$0")/lib/ssh-config.sh"
# =============================================================================

# Ensure the ssh_config block between BEGIN/END markers exists exactly once in a
# config file, replacing any prior version of that block. If no matching block
# is present, append it. This makes re-runs safe (no duplicate entries or
# accumulating blank lines). The new block content should be provided on stdin.
#
# Args: <config_file> <marker_name>   (block read from stdin)
sshconfig_upsert_block() {
    local config_file="$1" marker="$2"

    # Ensure file exists
    if [[ ! -f "$config_file" ]]; then
        touch "$config_file" && chmod 600 "$config_file"
    fi

    # Read the new block content from stdin.
    local block
    block=$(cat)

    local tmp="${config_file}.tmp.$$"

    if grep -q "^# --- BEGIN ${marker} ---" "$config_file" 2>/dev/null; then
        # Remove existing managed block (BEGIN..END inclusive), preserving all
        # other content. Uses substr() for portable marker matching across GNU
        # and BSD awk — avoids variable interpolation in regex patterns which
        # BSD awk doesn't support reliably.
        local begin_str="# --- BEGIN ${marker} ---" end_str="# --- END "
        awk -v bs="$begin_str" -v es="$end_str" '
            { if (substr($0, 1, length(bs)) == bs) p=1 }
            p && substr($0, 1, length(es)) == es { p=0; next }
            !p                              { print }
        ' "$config_file" > "${tmp}.clean" 2>/dev/null || cp "$config_file" "${tmp}.clean"

        # Collapse trailing blank lines left behind after block removal.
        awk '{ if (NF) { for(i=0;i<bl;i++) printf "\n"; bl=0; print } else bl++ }' \
            "${tmp}.clean" > "$tmp" 2>/dev/null || cp "${tmp}.clean" "$tmp"
    else
        # No existing block — preserve file as-is.
        cp "$config_file" "$tmp"
    fi

    rm -f "${tmp}.clean"

    # Append the new block with a leading blank separator, atomically replacing.
    {
        printf '\n%s\n' "$block"
    } >> "$tmp"
    mv "$tmp" "$config_file"
}

# Remove a config block delimited by BEGIN/END markers from an ssh_config file.
# Safe no-op if the block doesn't exist. Uses substr() for portability.
# Args: <config_file> <marker_name>
sshconfig_remove_block() {
    local config_file="$1" marker="$2"

    [[ -f "$config_file" ]] || return 0

    if ! grep -q "^# --- BEGIN ${marker} ---" "$config_file" 2>/dev/null; then
        return 0
    fi

    local begin_str="# --- BEGIN ${marker} ---" end_str="# --- END " tmp="${config_file}.tmp.$$"
    awk -v bs="$begin_str" -v es="$end_str" '
        { if (substr($0, 1, length(bs)) == bs) p=1 }
        p && substr($0, 1, length(es)) == es { p=0; next }
        !p                              { print }
    ' "$config_file" > "${tmp}.clean" 2>/dev/null || cp "$config_file" "${tmp}.clean"

    awk '{ if (NF) { for(i=0;i<bl;i++) printf "\n"; bl=0; print } else bl++ }' \
        "${tmp}.clean" > "$tmp" 2>/dev/null || cp "${tmp}.clean" "$tmp"
    rm -f "${tmp}.clean"
    mv "$tmp" "$config_file"
}

# Build a standard per-target ssh_config Host block for labadmin SSH access.
# Args: <short_name> <target_hostname> <priv_key_path>
sshconfig_target_block() {
    local short="$1" target="$2" key="$3"
    cat <<EOF

# --- BEGIN ${short} --- (managed by hosts/dev/setup.sh)
Host ${short}
    HostName ${target}
    User labadmin
    IdentityFile ${key}
    IdentitiesOnly yes
# --- END ${short} ---
EOF
}

# Build the github.com ssh_config block for git-over-SSH cloning using the
# labadmin-git deploy key. Intended to be installed on target hosts (not dev host).
sshconfig_github_block() {
    cat <<'BLOCK'
# --- BEGIN labadmin-git --- (managed by hosts/dev/setup.sh)
Host github.com
    IdentityFile ~/.ssh/id_git_ed25519
    IdentitiesOnly yes
# --- END labadmin-git ---
BLOCK
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "ERROR: This is a library file — source it instead of executing directly." >&2
    exit 1
fi