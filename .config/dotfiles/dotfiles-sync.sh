#!/bin/bash
set -euo pipefail

HOME_DIR="/home/$(whoami)"
DOT_DIR="$HOME_DIR/.dotfiles"

# Hook into the active graphical session's D-Bus. Required by both dconf
# (for the dump operations) and git-credential-libsecret (for keyring access
# during git push). The sync script sets this explicitly here rather than
# relying solely on the systemd import-environment call from .zshrc, because
# the service may run before the user's shell profile is sourced.
export DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$(id -u)/bus"

# -----------------------------------------------------------------------
# Temp file registration — all at the top, single trap
# -----------------------------------------------------------------------
# Declaring all mktemp calls here and covering them with one trap prevents
# the trap-clobbering bug: a second `trap ... EXIT` in bash silently replaces
# the first rather than appending to it.
CONFLICT_LOG=$(mktemp)
GIT_ERR=$(mktemp)
trap 'rm -f "$CONFLICT_LOG" "$GIT_ERR"' EXIT

function dotfiles {
    git --git-dir="$DOT_DIR" --work-tree="$HOME_DIR" "$@"
}

# -----------------------------------------------------------------------
# dconf subtrees — must match install.sh exactly
# -----------------------------------------------------------------------
# The safe_name derivation below must produce the same filenames as the
# installer. If you add or remove a subtree here, update install.sh too.
DCONF_SUBTREES=(
    "/org/gnome/desktop/"
    "/org/gnome/shell/"
    "/org/gnome/mutter/"
    "/org/gnome/terminal/legacy/"
)

mkdir -p "$HOME_DIR/.config/dotfiles"

# -----------------------------------------------------------------------
# 1. Dump and stage dconf subtrees
# -----------------------------------------------------------------------
for path in "${DCONF_SUBTREES[@]}"; do
    normalized=$(printf '%s' "$path" | sed 's|/\+$||')
    safe_name=$(printf '%s' "$normalized" | sed 's|/|-|g; s|^-||')
    target_ini="$HOME_DIR/.config/dotfiles/${safe_name}.ini"

    dconf dump "${path%/}/" > "$target_ini"

    # Stage unconditionally — including empty files. If a previously tracked
    # subtree is now empty (e.g. you uninstalled GNOME Terminal), the dump
    # produces an empty file. Staging it lets git record the truncation.
    # Without this, the old non-empty content stays in the index from the
    # prior commit, diff-index sees no change, and the stale data persists
    # in the repo indefinitely across all syncs.
    dotfiles add "$target_ini"
done

# -----------------------------------------------------------------------
# 2. Stage explicit tracked files
# -----------------------------------------------------------------------
# Guard with -f before each add. On a secondary machine, these files may not
# exist yet. git add on a missing path exits non-zero and kills the script
# under set -e. Only add files that are confirmed present on this machine.
for f in "$HOME_DIR/.zshrc" "$HOME_DIR/.config/dotfiles/install.sh"; do
    [ -f "$f" ] && dotfiles add "$f"
done

# -----------------------------------------------------------------------
# 3. Commit and push if anything changed
# -----------------------------------------------------------------------
if ! dotfiles diff-index --quiet HEAD --; then
    dotfiles commit -m "chore(auto): backup sync $(date +'%Y-%m-%d %H:%M:%S')"

    # Push failure is caught and routed to a desktop notification rather
    # than leaving the service in a silent failed state. The $'\n' syntax
    # produces a real newline in the notification body — \\n would write a
    # literal backslash-n string, which notify-send renders as-is.
    if ! dotfiles push origin main 2>"$GIT_ERR"; then
        ERR_MSG=$(cat "$GIT_ERR")
        notify-send -u critical \
            -i "dialog-error" \
            "Dotfiles Sync Failed" \
            "Push rejected — possible merge conflict or auth failure."$'\n'"$ERR_MSG"
        exit 1
    fi
fi