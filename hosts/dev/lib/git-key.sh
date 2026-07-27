#!/usr/bin/env bash
# =============================================================================
# Git deploy-key provisioning for dev-host setup.
# Handles: keypair generation, GitHub deploy-key registration (gh CLI), and
# installing the private key + github.com ssh_config block onto target hosts.
# Source this file: source "$(dirname "$0")/lib/git-key.sh"
# =============================================================================

# Generate an ed25519 keypair if it doesn't already exist (idempotent).
# Args: <key_path> [comment]   — key_path is the private key path; .pub appended for public.
gitkey_generate_keypair() {
    local key_path="$1" comment="${2:-$(whoami)@$(hostname)-$(date +%Y%m%d)}"

    if [[ -f "$key_path" ]]; then
        log_ok "Key already exists at $key_path — skipping generation."
        return 0
    fi

    ssh-keygen -t ed25519 -f "$key_path" -N '' -C "$comment" || {
        log_error "SSH key generation failed for: $key_path"
        return 1
    }
    chmod 600 "$key_path" && chmod 644 "${key_path}.pub"
    log_ok "Generated ed25519 keypair: $key_path"
}

# Register a public key as a read-only GitHub deploy key (idempotent).
# Falls back to manual instructions if gh CLI is unavailable or unauthenticated.
# Args: <repo_owner> <repo_name> <label> <public_key_file> [gh_scopes]
gitkey_register_deploy_key() {
    local owner="$1" repo="$2" label="$3" pub_key_file="$4" scopes="${5:-repo,read:public_key,write:public_key}"

    if ! command -v gh &>/dev/null; then
        log_warn "gh CLI not found — cannot auto-register deploy key."
        _gitkey_manual_instructions "$owner/$repo" "$label" "$pub_key_file"
        return 0
    fi

    # Authenticate if needed
    if ! gh auth status &>/dev/null; then
        log_info "Authenticating with GitHub via gh..."
        gh auth login --scopes "$scopes" || {
            log_error "gh authentication failed — skipping deploy key registration."
            return 1
        }
    fi

    # Idempotency: check if a deploy key with this label already exists
    local existing_id
    existing_id=$(gh api "/repos/${owner}/${repo}/keys?per_page=100" \
        --jq ".[] | select(.title == \"${label}\") | .id" 2>/dev/null || true)

    if [[ -n "$existing_id" ]]; then
        log_ok "Deploy key '${label}' already registered on GitHub (id: ${existing_id})."
        return 0
    fi

    # Register the public key as a read-only deploy key
    local gh_output
    gh_output=$(gh api "/repos/${owner}/${repo}/keys" \
        -X POST \
        -H "Accept: application/vnd.github+json" \
        -f title="${label}" \
        -f key="$(cat "$pub_key_file")" \
        -F read_only=true 2>&1) || true

    if echo "$gh_output" | grep -q '"id"'; then
        log_ok "Registered git public key as GitHub deploy key '${label}'."
    else
        log_warn "Could not auto-register deploy key via gh API. Manual registration required:"
        _gitkey_manual_instructions "${owner}/${repo}" "$label" "$pub_key_file"
    fi
}

_gitkey_manual_instructions() {
    local repo_ref="$1" label="$2" pub_key_file="$3"
    echo ""
    echo -e "${YELLOW}Manual step required:${NC}"
    echo "  Add a read-only deploy key on ${repo_ref}/settings/keys with:"
    echo "    Title: ${label}"
    echo "    Key:   (paste the contents of) ${pub_key_file}"
    cat "$pub_key_file"
}

# Install the git private key + github.com ssh_config block onto a target host.
# Idempotent — skips if ~/.ssh/id_git_ed25519 already present on target.
# Args: <target> [ssh_pass]  (passphrase only needed during first-time password bootstrap)
install_git_key_on_target() {
    local target="$1" ssh_pass="${2:-}"

    # Check idempotency: does the git private key already exist on the target?
    if [[ -n "$ssh_pass" ]] && command -v sshpass &>/dev/null; then
        _run_ssh "$target" "$ssh_pass" 'test -f ~/.ssh/id_git_ed25519 && echo present' || true
        local key_check="$SSH_OUTPUT"
    else
        SSH_OUTPUT=$(ssh -o BatchMode=yes -o ConnectTimeout=5 \
            -i "$PRIV_KEY" "labadmin@${target}" \
            'test -f ~/.ssh/id_git_ed25519 && echo present' 2>/dev/null || true)
        key_check="$SSH_OUTPUT"
    fi

    if [[ "$key_check" == "present" ]]; then
        log_ok "Git key already installed on ${target} — skipping."
        return 0
    fi

    log_info "Installing git private key + github.com ssh config on ${target}..."

    local block="$(_sshconfig_github_block_content)"

    if [[ -n "$ssh_pass" ]] && command -v sshpass &>/dev/null; then
        _run_ssh "$target" "$ssh_pass" "mkdir -p ~/.ssh && chmod 700 ~/.ssh" || return 1
        echo "$block" | _run_ssh_pipe "$target" "$ssh_pass" 'cat >> ~/.ssh/config'

        cat "$GIT_PRIV_KEY" | sshpass -p "$ssh_pass" ssh -o StrictHostKeyChecking=no \
            "labadmin@${target}" 'cat > ~/.ssh/id_git_ed25519 && chmod 600 ~/.ssh/id_git_ed25519' || return 1

        # Idempotently manage the github.com config block (remove old, re-add)
        sshpass -p "$ssh_pass" ssh -o StrictHostKeyChecking=no \
            "labadmin@${target}" 'grep -v "^# --- BEGIN labadmin-git ---" ~/.ssh/config 2>/dev/null | awk "/^# --- END labadmin-git ---/{p=0;next} !/^# --- BEGIN labadmin-git ---/{if(!p)print}" > ~/.ssh/config.tmp && mv ~/.ssh/config.tmp ~/.ssh/config' || true
        echo "$block" | sshpass -p "$ssh_pass" ssh -o StrictHostKeyChecking=no \
            "labadmin@${target}" 'cat >> ~/.ssh/config'

        log_ok "Git key + config installed on ${target} via password-SSH."
    else
        _run_ssh "$target" "" "mkdir -p ~/.ssh && chmod 700 ~/.ssh" || return 1
        echo "$block" | ssh -o BatchMode=yes \
            -i "$PRIV_KEY" "labadmin@${target}" 'cat >> ~/.ssh/config'

        cat "$GIT_PRIV_KEY" | ssh -o BatchMode=yes \
            -i "$PRIV_KEY" "labadmin@${target}" 'cat > ~/.ssh/id_git_ed25519 && chmod 600 ~/.ssh/id_git_ed25519' || return 1

        # Idempotently manage the github.com config block (remove old, re-add)
        ssh -o BatchMode=yes -i "$PRIV_KEY" "labadmin@${target}" \
            'grep -v "^# --- BEGIN labadmin-git ---" ~/.ssh/config 2>/dev/null | awk "/^# --- END labadmin-git ---/{p=0;next} !/^# --- BEGIN labadmin-git ---/{if(!p)print}" > ~/.ssh/config.tmp && mv ~/.ssh/config.tmp ~/.ssh/config' || true
        echo "$block" | ssh -o BatchMode=yes \
            -i "$PRIV_KEY" "labadmin@${target}" 'cat >> ~/.ssh/config'

        log_ok "Git key + config installed on ${target} via maintenance SSH."
    fi
}

# Execute a command on target host. Uses sshpass if password provided, else
# maintenance keypair. Stores stdout in global $SSH_OUTPUT for caller inspection.
_run_ssh() {
    local target="$1" pass="$2"; shift 2
    if [[ -n "$pass" ]] && command -v sshpass &>/dev/null; then
        SSH_OUTPUT=$(sshpass -p "$pass" ssh -o StrictHostKeyChecking=no \
            "labadmin@${target}" "$@" 2>/dev/null) || return 1
    else
        SSH_OUTPUT=$(ssh -o BatchMode=yes -i "$PRIV_KEY" \
            "labadmin@${target}" "$@" 2>/dev/null) || return 1
    fi
}

# Pipe stdin to target host (used for writing files via cat). Same branching logic.
_run_ssh_pipe() {
    local target="$1" pass="$2"; shift 2
    if [[ -n "$pass" ]] && command -v sshpass &>/dev/null; then
        sshpass -p "$pass" ssh -o StrictHostKeyChecking=no "labadmin@${target}" "$@"
    else
        ssh -o BatchMode=yes -i "$PRIV_KEY" "labadmin@${target}" "$@"
    fi
}

_sshconfig_github_block_content() {
    cat <<'BLOCK'
# --- BEGIN labadmin-git --- (managed by hosts/dev/setup.sh)
Host github.com
    IdentityFile ~/.ssh/id_git_ed25519
    IdentitiesOnly yes
# --- END labadmin-git ---
BLOCK
}

# Print manual bootstrap instructions when sshpass is unavailable. Covers both
# maintenance-key install (for SSH access) and git private-key + config install.
# Args: <target> <pub_key_file> <git_priv_key_file>
_bootstrap_manual_instructions() {
    local target="$1" pub_key_file="$2" git_priv_key="$3"

    log_warn "sshpass not installed — cannot automate. Manual bootstrap required:"
    echo ""
    echo -e "${YELLOW}Maintenance key (for SSH access):${NC}"
    echo "    ssh labadmin@${target}"
    echo "    mkdir -p ~/.ssh"
    echo "    cat >> ~/.ssh/authorized_keys <<< '\$(cat ${pub_key_file})'"
    echo "    chmod 700 ~/.ssh && chmod 600 ~/.ssh/authorized_keys"
    echo ""
    echo -e "${YELLOW}Git key (for cloning the repo):${NC}"
    echo "    # Copy this private key to ${target}:~/.ssh/id_git_ed25519"
    ssh labadmin@${target} "mkdir -p ~/.ssh && chmod 700 ~/.ssh" 2>/dev/null || true
    cat "$git_priv_key" | ssh labadmin@${target} \
        'cat > ~/.ssh/id_git_ed25519 && chmod 600 ~/.ssh/id_git_ed25519' 2>/dev/null || {
        echo "    (Could not copy automatically — paste the key manually:)"
        cat "$git_priv_key"
    }
    echo ""
    echo "    # Add to ${target}:~/.ssh/config:"
    echo '    Host github.com'
    echo '        IdentityFile ~/.ssh/id_git_ed25519'
    echo '        IdentitiesOnly yes'
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "ERROR: This is a library file — source it instead of executing directly." >&2
    exit 1
fi