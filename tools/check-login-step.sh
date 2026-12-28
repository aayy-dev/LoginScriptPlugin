#!/bin/bash
#
# Runs once at every startup, next to the login and never in its way: is
# LoginScriptPlugin still one of the login steps? Some macOS updates reset them.
#
# * If the step disappeared together with a macOS update, it's put back. macOS
#   uses the change from the next restart on.
# * If it disappeared without an update, somebody removed it on purpose, for
#   example in an emergency. Then it stays off until it's enabled by hand.
#   (configureplugin.sh disable notes that right away. If you remove the step in
#   another way, also run: echo off > .../LoginScriptPlugin/tools/last-seen)
# * After an update to a new major version it only writes to the log, because
#   the plugin should be tried by hand there first.
#
# Install as root:wheel, mode 755, together with configureplugin.sh in
# /Library/Application Support/LoginScriptPlugin/tools/, and load
# tools/local.LoginScriptPlugin.check.plist as a LaunchDaemon.

declare -r STEP="premount-root"
declare -r PLUGIN="/Library/Security/SecurityAgentPlugins/LoginScriptPlugin.bundle"
declare -r LOG="/var/log/wait-for-home.log"
declare -r TOOLS="$(cd "$(dirname "$0")" && pwd)"
declare -r STATE="$TOOLS/last-seen"     # macOS version and build, or "off"
declare -r UPDATING="/var/db/.AppleUpgrade"

function log() {
    echo "$(/bin/date '+%F %T') check: $*" >> "$LOG"
}

function read_rule() {
    local i
    for (( i = 0; i < 10; i++ )); do
        rule="$(/usr/bin/security authorizationdb read system.login.console 2>/dev/null)"
        [[ "$rule" == *"<string>"* ]] && return 0
        /bin/sleep 3
    done
    log "couldn't read the login steps"
    return 1
}

function enabled() {
    [[ "$rule" == *"LoginScriptPlugin:$STEP,"* ]]
}

current="$(/usr/bin/sw_vers -productVersion) $(/usr/bin/sw_vers -buildVersion)"
last="$(/bin/cat "$STATE" 2>/dev/null)"

# While macOS is finishing an update it uses its own original login steps, no
# matter what the list says. Nothing can be done about it here, but note it.
if [[ -e "$UPDATING" && "$last" != "off" ]]; then
    log "macOS is finishing an update and doesn't use the plugin for this login"
fi

read_rule || exit 1
if enabled; then
    [[ "$last" == "$current" ]] || echo "$current" > "$STATE"
    exit 0
fi

if [[ -z "$last" || "$last" == "off" ]]; then
    exit 0
elif [[ "$last" == "$current" ]]; then
    log "the login step was removed without a macOS update, leaving it off"
    echo "off" > "$STATE"
    exit 0
elif [[ "${last%%[. ]*}" != "${current%%[. ]*}" ]]; then
    log "the login step is gone after the update to macOS $current. Try the plugin on this version, then enable it by hand"
    exit 0
elif ! /usr/bin/codesign --verify --strict "$PLUGIN" 2>/dev/null; then
    log "the login step is gone after the update to macOS $current, and the plugin is damaged or missing. Not putting it back"
    exit 1
fi

result="$(/bin/bash "$TOOLS/configureplugin.sh" enable "$STEP" 2>&1)"
read_rule || exit 1
if enabled; then
    echo "$current" > "$STATE"
    log "the update to macOS $current removed the login step. Put back, restart the Mac to use it"
else
    log "the update to macOS $current removed the login step and it couldn't be put back: ${result//$'\n'/; }"
    exit 1
fi
