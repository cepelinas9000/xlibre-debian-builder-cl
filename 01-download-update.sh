#!/usr/bin/env bash

#download all repositories
# XXX: move repo map to yaml or something

GIT_PROTO="https"

REPOS_DIR="git-repos"

declare -A REPO_MAP=(
    [xlibre]=cepelinas9000/xlibre-meta
    [xorgproto]=X11Libre/mirror.fdo.xorgproto
    [xlibre-server]=X11Libre/xserver

    [xserver-xlibre-input-elographics]=X11Libre/xf86-input-elographics
    [xserver-xlibre-input-evdev]=X11Libre/xf86-input-evdev
    [xserver-xlibre-input-joystick]=X11Libre/xf86-input-joystick
    [xserver-xlibre-input-keyboard]=X11Libre/xf86-input-keyboard
    [xserver-xlibre-input-libinput]=X11Libre/xf86-input-libinput
    [xserver-xlibre-input-mouse]=X11Libre/xf86-input-mouse
    [xserver-xlibre-input-synaptics]=X11Libre/xf86-input-synaptics
    [xserver-xlibre-input-vmmouse]=X11Libre/xf86-input-vmmouse
    [xserver-xlibre-input-void]=X11Libre/xf86-input-void
    [xserver-xlibre-input-wacom]=X11Libre/xf86-input-wacom

    [xserver-xlibre-video-amdgpu]=X11Libre/xf86-video-amdgpu
    [xserver-xlibre-video-ati]=X11Libre/xf86-video-ati
    [xserver-xlibre-video-dummy]=X11Libre/xf86-video-dummy
    [xserver-xlibre-video-fbdev]=X11Libre/xf86-video-fbdev
    [xserver-xlibre-video-intel]=X11Libre/xf86-video-intel
    [xserver-xlibre-video-nouveau]=X11Libre/xf86-video-nouveau
    [xserver-xlibre-video-qxl]=X11Libre/xf86-video-qxl
    [xserver-xlibre-video-sisusb]=X11Libre/xf86-video-sisusb
    [xserver-xlibre-video-vesa]=X11Libre/xf86-video-vesa
    [xserver-xlibre-video-vmware]=X11Libre/xf86-video-vmware
    [xserver-xlibre-video-voodoo]=X11Libre/xf86-video-voodoo
)

if [[ -t 1 ]]; then
    C_RESET=$'\e[0m'; C_BLUE=$'\e[34m'; C_GREEN=$'\e[32m'
    C_YELLOW=$'\e[33m'; C_RED=$'\e[31m'
else
    C_RESET=""; C_BLUE=""; C_GREEN=""; C_YELLOW=""; C_RED=""
fi

log()      { printf '%s[%s]%s %s\n'  "$C_BLUE"   "$(date '+%H:%M:%S')" "$C_RESET" "$*"; }
log_ok()   { printf '%s[%s]%s %s\n'  "$C_GREEN"  "$(date '+%H:%M:%S')" "$C_RESET" "$*"; }
log_warn() { printf '%s[%s] WARN:%s %s\n' "$C_YELLOW" "$(date '+%H:%M:%S')" "$C_RESET" "$*" >&2; }
log_err()  { printf '%s[%s] ERROR:%s %s\n' "$C_RED" "$(date '+%H:%M:%S')" "$C_RESET" "$*" >&2; }



url_for() {
    local dir="$1"
    local slug="${REPO_MAP[$dir]:-}"
    if [[ -z "$slug" ]]; then
        log_err "no mapping for '$dir'"
        return 1
    fi
    printf '%s://github.com/%s.git' "$GIT_PROTO" "$slug"
}

for dir in "${!REPO_MAP[@]}"; do
    if [ -d "$REPOS_DIR/$dir" ]; then
	echo -e "\e[34mUpdating\e[0m: $dir"
	git -C "$REPOS_DIR/$dir" pull
    else
	echo -e "\e[0;33mCloning\e[0m: $dir"
	giturl=$(url_for $dir)
	
	git clone $giturl $REPOS_DIR/$dir|| { echo "Failed to enter directory: $REPOS_DIR/$dir"; exit 1; }
    fi


done
