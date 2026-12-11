#!/bin/sh
# Serein Package Repository Setup Script
# Detects distribution (Ubuntu/Debian, Fedora, openSUSE, Arch Linux,
# Void Linux (glibc, via AppImage)),
# imports and verifies the GPG signing key, and configures the package repository.
set -eu

BASE_URL="${SEREIN_REPO_BASE_URL:-https://viceverse-cz.github.io/Serein}"
CHANNEL="${SEREIN_CHANNEL:-nightly}"
# EXPECTED_FINGERPRINT is unused on the Void/AppImage path: no signed
# repository is configured there, integrity is checked via SHA256SUMS.txt.
EXPECTED_FINGERPRINT="${SEREIN_FINGERPRINT:-CA19DA939E9BCAB500751CE480FE95CAD86141A5}"
# Void/AppImage only: pin an exact release tag or an exact AppImage URL.
# Unset (empty) means resolve dynamically from the GitHub releases API.
RELEASE_TAG="${SEREIN_RELEASE_TAG:-}"
APPIMAGE_URL_PIN="${SEREIN_APPIMAGE_URL:-}"

if [ "$(id -u)" -ne 0 ]; then
    if command -v sudo >/dev/null 2>&1; then
        SUDO="sudo"
    elif command -v doas >/dev/null 2>&1; then
        SUDO="doas"
    else
        printf ' ✖ error: sudo or doas is required to install system packages.\n' >&2
        exit 1
    fi
else
    SUDO=""
fi

# Styling & Colors
BOLD=$(printf '\033[1m')
DIM=$(printf '\033[2m')
BLUE=$(printf '\033[1;34m')
CYAN=$(printf '\033[1;36m')
GREEN=$(printf '\033[1;32m')
PURPLE=$(printf '\033[1;35m')
YELLOW=$(printf '\033[1;33m')
RED=$(printf '\033[1;31m')
NC=$(printf '\033[0m')

# Disable colors if not running in a terminal
if [ ! -t 1 ]; then
    BOLD=""
    DIM=""
    BLUE=""
    CYAN=""
    GREEN=""
    PURPLE=""
    YELLOW=""
    RED=""
    NC=""
fi

banner() {
    printf '%b' "${CYAN}"
    cat << 'EOF'
     _____ _____ ____  _____ ___ _   _ 
    /  ___|  ___|  _ \| ____|_ _| \ | |
    \ `--.| |__ | |_) | |__  | ||  \| |
     `--. \  __||  _ <|  __| | || |\  |
    /\__/ / |___| | \ \ |___ | || | \ |
    \____/\____/|_|  \_\____/|___|_| \_|
EOF
    printf '%b\n' "${DIM} Lightweight, native Discord client in Rust${NC}\n"
}

log() {
    printf " %b::%b %s\n" "${BLUE}" "${NC}" "$1"
}

success() {
    printf " %b✔%b %s\n" "${GREEN}" "${NC}" "$1"
}

warn() {
    printf " %b!%b %s\n" "${YELLOW}" "${NC}" "$1"
}

error() {
    printf " %b✖ error:%b %s\n" "${RED}" "${NC}" "$1" >&2
    exit 1
}

# Ensure required download tools exist
if command -v curl >/dev/null 2>&1; then
    download() { curl --fail --silent --show-error --location "$1" -o "$2"; }
elif command -v wget >/dev/null 2>&1; then
    download() { wget --quiet -O "$2" "$1"; }
else
    error "Either curl or wget is required to download repository configuration."
fi

# Verify GPG key fingerprint matches expected signing key
verify_key() {
    keyfile="$1"
    if ! command -v gpg >/dev/null 2>&1; then
        error "gpg is required to verify the signing key."
    fi
    fingerprint=$(gpg --batch --show-keys --with-colons "$keyfile" 2>/dev/null | awk -F: '$1 == "fpr" {print $10; exit}')
    if [ -z "$fingerprint" ]; then
        error "Could not extract fingerprint from downloaded signing key."
    fi
    # Normalize uppercase
    fingerprint=$(echo "$fingerprint" | tr '[:lower:]' '[:upper:]')
    expected=$(echo "$EXPECTED_FINGERPRINT" | tr '[:lower:]' '[:upper:]')
    if [ "$fingerprint" != "$expected" ]; then
        error "GPG fingerprint mismatch! Expected: $expected, Got: $fingerprint. Refusing to install untrusted key."
    fi
    success "Cryptographic key verified (${DIM}$fingerprint${NC})"
}

# Resolve the AppImage download URL for Void (see void_install_appimage).
# Prints three lines: download URL, asset basename, release tag.
# Also sets APPIMAGE_URL / APPIMAGE_BASENAME / APPIMAGE_TAG.
# A pinned SEREIN_APPIMAGE_URL wins, then SEREIN_RELEASE_TAG, then the
# newest release matching CHANNEL in the GitHub releases API. Fails closed
# (error) on any ambiguity instead of guessing a download URL.
resolve_appimage_url() {
    APPIMAGE_URL=""
    APPIMAGE_BASENAME=""
    APPIMAGE_TAG=""

    if [ -n "$APPIMAGE_URL_PIN" ]; then
        APPIMAGE_URL="$APPIMAGE_URL_PIN"
        pinned_base="${APPIMAGE_URL%%\?*}"
        APPIMAGE_BASENAME="${pinned_base##*/}"
        case "$APPIMAGE_URL" in
            */releases/download/*)
                pinned_rest="${APPIMAGE_URL#*/releases/download/}"
                APPIMAGE_TAG="${pinned_rest%%/*}"
                ;;
        esac
        if [ -z "$APPIMAGE_BASENAME" ]; then
            error "SEREIN_APPIMAGE_URL does not contain a file name: $APPIMAGE_URL_PIN"
        fi
        printf '%s\n%s\n%s\n' "$APPIMAGE_URL" "$APPIMAGE_BASENAME" "$APPIMAGE_TAG"
        return 0
    fi

    # Upstream channel vocabulary is nightly/production (see build.py);
    # 'stable' is kept as a deprecated synonym for production.
    case "$CHANNEL" in
        nightly) want_pre="true" ;;
        production|stable) want_pre="false" ;;
        *) error "SEREIN_CHANNEL must be 'nightly' or 'production' ('stable' is a deprecated synonym) for the Void AppImage install; see https://github.com/ViceVerse-cz/Serein/releases" ;;
    esac

    if [ -n "${TEMP_DIR:-}" ]; then
        releases_json="$TEMP_DIR/releases.json"
    else
        releases_json=$(mktemp)
    fi
    if [ -n "$RELEASE_TAG" ]; then
        api_url="https://api.github.com/repos/ViceVerse-cz/Serein/releases/tags/$RELEASE_TAG"
    elif [ "$want_pre" = "false" ]; then
        # Page 1 of the releases list is all prerelease nightlies, so a
        # production release can never be found there; /latest is the
        # newest non-prerelease, non-draft release (single object).
        api_url="https://api.github.com/repos/ViceVerse-cz/Serein/releases/latest"
    else
        api_url="https://api.github.com/repos/ViceVerse-cz/Serein/releases?per_page=30"
    fi
    if [ "$want_pre" = "false" ] && [ -z "$RELEASE_TAG" ]; then
        download "$api_url" "$releases_json" || error "No production/stable Serein release published yet (no release at $api_url, or the request failed); use the nightly channel or pin SEREIN_RELEASE_TAG/SEREIN_APPIMAGE_URL. See https://github.com/ViceVerse-cz/Serein/releases"
    else
        download "$api_url" "$releases_json" || error "Failed to query the GitHub releases API ($api_url). Pin SEREIN_APPIMAGE_URL or SEREIN_RELEASE_TAG, or install manually from https://github.com/ViceVerse-cz/Serein/releases"
    fi

    resolved=""
    if command -v jq >/dev/null 2>&1; then
        resolved=$(jq -r --argjson want_pre "$want_pre" --arg tag_pin "$RELEASE_TAG" '(if type == "array" then . else [.] end) | map(select(($tag_pin == "") or (.tag_name == $tag_pin))) | map(select(($tag_pin != "") or (.prerelease == $want_pre))) | map(.tag_name as $t | .assets[]? | select(.name | test("-Linux-X64\\.AppImage$")) | {url: .browser_download_url, name: .name, tag: $t}) | .[0] | if . == null then empty else .url, .name, .tag end' "$releases_json" 2>/dev/null || true)
    fi
    if [ -z "$resolved" ]; then
        # shellcheck disable=SC2016 # $vars are awk variables (-v), not shell expansions.
        awk_prog='
            /"tag_name"[[:space:]]*:/ { v = $0; sub(/^[^:]*:[[:space:]]*"/, "", v); sub(/".*$/, "", v); cur_tag = v; cur_pre = ""; pending = ""; next }
            /"prerelease"[[:space:]]*:/ { if ($0 ~ /true/) cur_pre = "true"; else if ($0 ~ /false/) cur_pre = "false"; next }
            /"name"[[:space:]]*:/ { v = $0; sub(/^[^:]*:[[:space:]]*"/, "", v); sub(/".*$/, "", v); pending = v; next }
            /"browser_download_url"[[:space:]]*:/ {
                if (pending ~ /-Linux-X64\.AppImage$/ && ((tag_pin != "" && cur_tag == tag_pin) || (tag_pin == "" && cur_pre == want_pre))) {
                    v = $0; sub(/^[^:]*:[[:space:]]*"/, "", v); sub(/".*$/, "", v);
                    print v; print pending; print cur_tag; exit
                }
                pending = ""; next
            }'
        resolved=$(awk -v want_pre="$want_pre" -v tag_pin="$RELEASE_TAG" "$awk_prog" "$releases_json")
        if [ -z "$resolved" ]; then
            # Compact (single-line) JSON glues keys to neighbouring tokens
            # (e.g. assets:[{"name":…); split before each relevant key so
            # the per-line parser above sees standalone key lines.
            resolved=$(sed -e 's/"tag_name"/\n"tag_name"/g' -e 's/"prerelease"/\n"prerelease"/g' -e 's/"name"/\n"name"/g' -e 's/"browser_download_url"/\n"browser_download_url"/g' "$releases_json" | awk -v want_pre="$want_pre" -v tag_pin="$RELEASE_TAG" "$awk_prog")
        fi
    fi
    if [ -z "$resolved" ]; then
        error "Could not find a Linux x86_64 AppImage asset for channel '$CHANNEL'${RELEASE_TAG:+ (tag $RELEASE_TAG)} in the GitHub releases API (no production/stable release with an AppImage asset may be published yet). Refusing to guess a download URL; use the nightly channel, install manually from https://github.com/ViceVerse-cz/Serein/releases, or pin SEREIN_APPIMAGE_URL/SEREIN_RELEASE_TAG."
    fi

    APPIMAGE_URL=$(printf '%s\n' "$resolved" | sed -n '1p')
    APPIMAGE_BASENAME=$(printf '%s\n' "$resolved" | sed -n '2p')
    APPIMAGE_TAG=$(printf '%s\n' "$resolved" | sed -n '3p')
    # A JSON null field surfaces as the literal string "null" via jq.
    case "$APPIMAGE_URL" in null) APPIMAGE_URL="" ;; esac
    case "$APPIMAGE_BASENAME" in null) APPIMAGE_BASENAME="" ;; esac
    if [ -z "$APPIMAGE_URL" ] || [ -z "$APPIMAGE_BASENAME" ]; then
        error "GitHub releases API did not return a usable AppImage URL. Refusing to guess; see https://github.com/ViceVerse-cz/Serein/releases"
    fi
    printf '%s\n%s\n%s\n' "$APPIMAGE_URL" "$APPIMAGE_BASENAME" "$APPIMAGE_TAG"
}

# Void Linux (glibc) has no native Serein packages, so install the upstream
# AppImage: dependencies via xbps, the AppImage itself under ~/.local/bin
# (keeping its versioned file name, which the built-in updater needs) with
# a stable `serein` symlink pointing at it.
void_install_appimage() {
    resolved_file="$TEMP_DIR/appimage-resolved.txt"
    resolve_appimage_url > "$resolved_file"
    APPIMAGE_URL=$(sed -n '1p' "$resolved_file")
    APPIMAGE_BASENAME=$(sed -n '2p' "$resolved_file")
    APPIMAGE_TAG=$(sed -n '3p' "$resolved_file")
    case "$APPIMAGE_URL" in null) APPIMAGE_URL="" ;; esac
    case "$APPIMAGE_BASENAME" in null) APPIMAGE_BASENAME="" ;; esac
    case "$APPIMAGE_TAG" in null) APPIMAGE_TAG="" ;; esac
    if [ -z "$APPIMAGE_URL" ] || [ -z "$APPIMAGE_BASENAME" ]; then
        error "Could not resolve the Serein AppImage download URL. See https://github.com/ViceVerse-cz/Serein/releases"
    fi

    # Validate the resolved download centrally — this covers the pin, the
    # API, and any desync in the 3-line round-trip above — before anything
    # is written outside TEMP_DIR. The basename becomes a file name under
    # ~/.local/bin, so it must be a plain *.AppImage name, and the URL must
    # be a plain https:// URL whose final component is that basename.
    case "$APPIMAGE_URL" in
        https://*) ;;
        *) error "Refusing AppImage URL without an https:// scheme: $APPIMAGE_URL" ;;
    esac
    case "$APPIMAGE_URL" in
        *".."*|*%2e*|*%2E*|*%2f*|*%2F*)
            error "Refusing AppImage URL containing '..' or encoded traversal: $APPIMAGE_URL"
            ;;
    esac
    if printf '%s' "$APPIMAGE_URL" | grep -q '[^[:print:]]' || printf '%s' "$APPIMAGE_URL" | grep -q '[[:space:]]'; then
        error "Refusing AppImage URL containing whitespace or control characters."
    fi
    case "$APPIMAGE_BASENAME" in
        ""|"."|".."|*/*)
            error "Refusing invalid AppImage file name: $APPIMAGE_BASENAME"
            ;;
        *.AppImage) ;;
        *) error "Refusing AppImage file name without a .AppImage suffix: $APPIMAGE_BASENAME" ;;
    esac
    if printf '%s' "$APPIMAGE_BASENAME" | grep -q '[^[:print:]]' || printf '%s' "$APPIMAGE_BASENAME" | grep -q '[[:space:]]'; then
        error "Refusing AppImage file name containing whitespace or control characters: $APPIMAGE_BASENAME"
    fi
    url_tail="${APPIMAGE_URL%%\?*}"
    url_tail="${url_tail##*/}"
    if [ "$url_tail" != "$APPIMAGE_BASENAME" ]; then
        error "Refusing inconsistent AppImage resolution (URL ends with '$url_tail' but asset name is '$APPIMAGE_BASENAME')."
    fi
    if [ -n "$APPIMAGE_TAG" ]; then
        log "Resolved Serein release ${BOLD}$APPIMAGE_TAG${NC}: $APPIMAGE_URL"
    else
        log "Resolved Serein AppImage: $APPIMAGE_URL"
    fi

    log "Installing Void Linux dependencies for Serein..."
    # shellcheck disable=SC2086 # $SUDO is intentionally word-split (empty for root).
    $SUDO xbps-install -Sy \
        gtk4 libwebkitgtk60 libsoup3 \
        gstreamer1 gst-plugins-base1 gst-plugins-good1 gst-libav \
        gstreamer1-pipewire dbus \
        alsa-lib libpulseaudio vulkan-loader libglvnd \
        libxkbcommon libxkbcommon-x11 wayland \
        libX11 libXcursor libXi libXrandr libxcb \
        fuse3 xdg-desktop-portal \
        || error "Failed to install Void Linux dependencies with xbps-install."

    if [ ! -r /dev/fuse ] || [ ! -w /dev/fuse ]; then
        warn "The FUSE device (/dev/fuse) is not readable/writable, so the AppImage cannot mount at runtime. Load the fuse module (or run the installed AppImage with --appimage-extract-and-run) if launching Serein fails."
    fi

    appimage_tmp="$TEMP_DIR/$APPIMAGE_BASENAME"
    sha_url="${APPIMAGE_URL%/*}/SHA256SUMS.txt"
    log "Downloading ${BOLD}$APPIMAGE_BASENAME${NC}..."
    download "$APPIMAGE_URL" "$appimage_tmp" || { rm -f "$appimage_tmp"; error "Failed to download the Serein AppImage from $APPIMAGE_URL"; }
    download "$sha_url" "$TEMP_DIR/SHA256SUMS.txt" || { rm -f "$appimage_tmp"; error "Failed to download SHA256SUMS.txt from $sha_url; refusing to install an unverified AppImage."; }

    expected_sum=$(awk -v target="$APPIMAGE_BASENAME" '{ name = $2; sub(/\r$/, "", name); sub(/^\.\//, "", name); sub(/^\*/, "", name); if (name == target) { hash = $1; sub(/\r$/, "", hash); print hash; exit } }' "$TEMP_DIR/SHA256SUMS.txt")
    if [ -z "$expected_sum" ]; then
        rm -f "$appimage_tmp"
        error "SHA256SUMS.txt has no entry for $APPIMAGE_BASENAME; refusing to install an unverified AppImage."
    fi
    if command -v sha256sum >/dev/null 2>&1; then
        actual_sum=$(sha256sum "$appimage_tmp" | awk '{print $1}')
    elif command -v xbps-digest >/dev/null 2>&1; then
        # xbps-digest defaults to sha256.
        actual_sum=$(xbps-digest "$appimage_tmp" 2>/dev/null || true)
    else
        rm -f "$appimage_tmp"
        error "Neither sha256sum nor xbps-digest is available to verify the AppImage; refusing to install it unverified."
    fi
    expected_sum=$(printf '%s' "$expected_sum" | tr '[:upper:]' '[:lower:]')
    actual_sum=$(printf '%s' "$actual_sum" | tr '[:upper:]' '[:lower:]')
    if [ "$actual_sum" != "$expected_sum" ]; then
        rm -f "$appimage_tmp"
        error "SHA256 mismatch for $APPIMAGE_BASENAME (expected $expected_sum, got $actual_sum). Refusing to install."
    fi
    success "SHA256 checksum verified for $APPIMAGE_BASENAME"

    if [ -z "${HOME:-}" ]; then
        rm -f "$appimage_tmp"
        error "HOME is not set; cannot install the AppImage to ~/.local/bin."
    fi
    bin_dir="$HOME/.local/bin"
    installed_appimage="$bin_dir/$APPIMAGE_BASENAME"
    mkdir -p "$bin_dir" || { rm -f "$appimage_tmp"; error "Failed to create $bin_dir."; }
    install -m 755 "$appimage_tmp" "$installed_appimage" || { rm -f "$appimage_tmp"; error "Failed to install the AppImage to $installed_appimage."; }
    rm -f "$appimage_tmp"
    ln -sfn "$installed_appimage" "$bin_dir/serein" || error "Installed $installed_appimage but failed to create the $bin_dir/serein symlink."
    success "Serein AppImage installed to $installed_appimage"

    extract_dir="$TEMP_DIR/appimage-extract"
    mkdir -p "$extract_dir" || warn "Could not create $extract_dir; skipping icon/desktop installation."
    if [ -d "$extract_dir" ]; then
        if (cd "$extract_dir" && "$installed_appimage" --appimage-extract >/dev/null 2>&1); then
            icons_src="$extract_dir/squashfs-root/usr/share/icons/hicolor"
            if [ -d "$icons_src" ]; then
                for icon_file in "$icons_src"/*/*/*; do
                    [ -e "$icon_file" ] || continue
                    icon_rel="${icon_file#"$icons_src"/}"
                    icon_dir="$HOME/.local/share/icons/hicolor/$(dirname "$icon_rel")"
                    if [ -d "$icon_dir" ] || mkdir -p "$icon_dir"; then
                        cp "$icon_file" "$icon_dir/" || warn "Could not copy icon $icon_file."
                    else
                        warn "Could not copy icon $icon_file."
                    fi
                done
            fi

            desktop_src=""
            if [ -f "$extract_dir/squashfs-root/cz.viceverse.serein.desktop" ]; then
                desktop_src="$extract_dir/squashfs-root/cz.viceverse.serein.desktop"
            elif [ -f "$extract_dir/squashfs-root/usr/share/applications/cz.viceverse.serein.desktop" ]; then
                desktop_src="$extract_dir/squashfs-root/usr/share/applications/cz.viceverse.serein.desktop"
            fi
            if [ -n "$desktop_src" ]; then
                mkdir -p "$HOME/.local/share/applications" || warn "Could not create $HOME/.local/share/applications."
                # Rewrite Exec=/TryExec= without sed replacement semantics
                # (a $HOME containing &, | or \ would corrupt those), via
                # awk with the path passed through the environment, into a
                # temp file that is moved into place only on success.
                # Only the first Exec=/TryExec= of the main [Desktop Entry]
                # section is rewritten; [Desktop Action …] entries (none in
                # the upstream file) are left untouched.
                exec_path="$installed_appimage"
                if printf '%s' "$exec_path" | grep -q '[[:space:]"]'; then
                    # shellcheck disable=SC2016 # the $ is a literal for sed, not a shell expansion.
                    exec_escaped=$(printf '%s' "$exec_path" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\$/\\\$/g' -e 's/`/\\`/g')
                    exec_path="\"$exec_escaped\""
                fi
                desktop_tmp="$TEMP_DIR/cz.viceverse.serein.desktop"
                if EXEC_PATH="$exec_path" awk '
                    /^\[Desktop Action / { in_action = 1 }
                    /^Exec=/ && !in_action && !done_exec { print "Exec=" ENVIRON["EXEC_PATH"]; done_exec = 1; next }
                    /^TryExec=/ && !in_action && !done_try { print "TryExec=" ENVIRON["EXEC_PATH"]; done_try = 1; next }
                    { print }' "$desktop_src" > "$desktop_tmp" && mv "$desktop_tmp" "$HOME/.local/share/applications/cz.viceverse.serein.desktop"; then
                    :
                else
                    warn "Could not install the desktop entry."
                fi
            else
                warn "No .desktop file found inside the AppImage; skipping desktop entry installation."
            fi

            if command -v update-desktop-database >/dev/null 2>&1; then
                update-desktop-database "$HOME/.local/share/applications" >/dev/null 2>&1 || true
            fi
            if command -v gtk-update-icon-cache >/dev/null 2>&1; then
                gtk-update-icon-cache -f -t "$HOME/.local/share/icons/hicolor" >/dev/null 2>&1 || true
            fi
        else
            warn "Could not extract the AppImage (--appimage-extract failed); icons and desktop entry were not installed."
        fi
    fi

    if command -v ldconfig >/dev/null 2>&1; then
        if ! ldconfig -p 2>/dev/null | grep -q 'libwebkitgtk-6\.0\.so\.4'; then
            warn "libwebkitgtk-6.0.so.4 not found; Serein needs the libwebkitgtk60 package. Re-run the installer or install it with: $SUDO xbps-install -Sy libwebkitgtk60"
        fi
    else
        found_webkit="false"
        for webkit_lib in /usr/lib/libwebkitgtk-6.0.so.*; do
            if [ -e "$webkit_lib" ]; then
                found_webkit="true"
            fi
        done
        if [ "$found_webkit" != "true" ]; then
            warn "libwebkitgtk-6.0.so.4 not found; Serein needs the libwebkitgtk60 package. Re-run the installer or install it with: $SUDO xbps-install -Sy libwebkitgtk60"
        fi
    fi
}

banner

if [ ! -f /etc/os-release ]; then
    error "/etc/os-release not found. Unsupported Linux distribution."
fi

. /etc/os-release

DISTRO_ID="$ID"
case " ${ID_LIKE:-} " in
    *" arch "*) DISTRO_ID="arch" ;;
    # Fedora remixes (Nobara, Ultramarine) share Fedora's VERSION_ID and libraries.
    *" fedora "*) DISTRO_ID="fedora" ;;
esac

ARCH=$(uname -m)
case "$ARCH" in
    x86_64) DEB_ARCH=amd64 ;;
    aarch64|arm64)
        [ "$DISTRO_ID:${VERSION_ID:-}" = ubuntu:26.04 ] || \
            error "Architecture $ARCH is supported only on Ubuntu 26.04."
        DEB_ARCH=arm64
        ;;
    *)
        error "Architecture $ARCH is not currently supported by Serein package repositories."
        ;;
esac

# Native packages must match the distribution that built their shared libraries.
MODE="native"
case "$DISTRO_ID:${VERSION_ID:-}" in
    ubuntu:26.04) REPO_PATH="ubuntu-26.04/$DEB_ARCH/apt" ;;
    fedora:43|fedora:44) REPO_PATH="fedora-$VERSION_ID/$ARCH/rpm" ;;
    opensuse-tumbleweed:*) REPO_PATH="opensuse-tumbleweed/$ARCH/rpm" ;;
    arch:*) REPO_PATH="arch/$ARCH/arch" ;;
    void:*)
        # The Void AppImage is glibc-linked (glibc >= 2.39, x86_64 only);
        # musl cannot run it. Check musl first, before any download.
        is_musl="false"
        void_arch=$(xbps-uhelper arch 2>/dev/null || true)
        case "$void_arch" in
            *musl*) is_musl="true" ;;
        esac
        if [ -e /lib/ld-musl-x86_64.so.1 ]; then
            is_musl="true"
        fi
        if [ "$is_musl" = "true" ]; then
            error "Void Linux musl is not supported: the Serein AppImage is glibc-linked (glibc >= 2.39, x86_64 only); build from source instead (https://github.com/ViceVerse-cz/Serein)."
        fi
        REPO_PATH="void/$ARCH/appimage"
        MODE="appimage"
        ;;
    *) error "No matching native repository for $ID ${VERSION_ID:-rolling}. Use the Flatpak bundle." ;;
esac
REPO_URL="$BASE_URL/$CHANNEL/$REPO_PATH"
TEMP_DIR=$(mktemp -d)
trap 'rm -rf "$TEMP_DIR"' EXIT HUP INT TERM
KEY_URL="$REPO_URL/serein.asc"
KEY_FILE="$TEMP_DIR/serein.asc"

if [ "$MODE" = "native" ]; then
    log "Configuring Serein ${BOLD}${CHANNEL}${NC} repository for ${BOLD}${PRETTY_NAME:-$ID}${NC} (${ARCH})..."
    log "Fetching official signing key..."
    download "$KEY_URL" "$KEY_FILE" || error "Signing key unavailable for this distribution; its signed repository must be published before setup."
    verify_key "$KEY_FILE"
fi

INSTALL_CMD=""

case "$DISTRO_ID" in
    ubuntu)
        log "Installing APT keyring and source list..."
        $SUDO install -Dm644 "$KEY_FILE" /etc/apt/keyrings/serein.asc

        printf 'deb [arch=%s signed-by=/etc/apt/keyrings/serein.asc] %s ./\n' "$DEB_ARCH" "$REPO_URL" | \
            $SUDO tee /etc/apt/sources.list.d/serein.list >/dev/null

        log "Updating APT package lists..."
        $SUDO apt-get update -o Dir::Etc::sourcelist="sources.list.d/serein.list" -o Dir::Etc::sourceparts="-" >/dev/null 2>&1 || $SUDO apt-get update >/dev/null 2>&1

        INSTALL_CMD="$SUDO apt install serein"
        ;;

    fedora)
        log "Importing RPM key and configuring DNF repository..."

        REPO_FILE="$TEMP_DIR/serein.repo"
        download "$REPO_URL/serein.repo" "$REPO_FILE"
        $SUDO rpm --import "$KEY_FILE"
        $SUDO install -m644 "$REPO_FILE" /etc/yum.repos.d/serein.repo

        INSTALL_CMD="$SUDO dnf install serein"
        ;;

    opensuse-tumbleweed)
        log "Importing RPM key and configuring Zypper repository..."
        $SUDO rpm --import "$KEY_FILE"

        REPO_FILE="$TEMP_DIR/serein.repo"
        download "$REPO_URL/serein.repo" "$REPO_FILE"
        $SUDO install -m644 "$REPO_FILE" /etc/zypp/repos.d/serein.repo
        $SUDO zypper --non-interactive refresh serein-$CHANNEL >/dev/null 2>&1 || true

        INSTALL_CMD="$SUDO zypper install serein"
        ;;

    arch)
        log "Importing key into Pacman keyring..."
        $SUDO pacman-key --add "$KEY_FILE" >/dev/null 2>&1
        $SUDO pacman-key --lsign-key "$EXPECTED_FINGERPRINT" >/dev/null 2>&1

        PACMAN_CONF="/etc/pacman.conf"

        if grep -q "\[serein\]" "$PACMAN_CONF"; then
            log "Repository [serein] already present in $PACMAN_CONF."
        else
            printf '\n[serein]\nSigLevel = Required\nServer = %s\n' "$REPO_URL" | \
                $SUDO tee -a "$PACMAN_CONF" >/dev/null
        fi

        # Refresh the Serein database alone. Refreshing every database without upgrading
        # (`pacman -Sy`) is a partial upgrade, which Arch does not support, and installing
        # Serein should not force a full system upgrade either.
        SEREIN_CONF="$TEMP_DIR/pacman-serein.conf"
        # Keep the system's options and the Serein section only; an Include among the options
        # could bring other repositories back in.
        awk '/^\[options\]/ { part = 1; print; next }
             /^\[serein\]/ { part = 2; print; next }
             /^\[/ { part = 0 }
             part == 1 && /^[[:space:]]*Include[[:space:]]*=/ { next }
             part' "$PACMAN_CONF" > "$SEREIN_CONF"
        log "Refreshing the Serein package database..."
        $SUDO pacman -Sy --config "$SEREIN_CONF" >/dev/null 2>&1 || \
            warn "Could not refresh the Serein package database; run 'sudo pacman -Syu' before installing."

        INSTALL_CMD="$SUDO pacman -S serein"
        ;;

    void)
        # Void gets no repository/keyring: the AppImage install (deps,
        # download, checksum, ~/.local/bin) happens only inside
        # void_install_appimage, i.e. after the confirmation prompt below,
        # so declining the prompt downloads nothing.
        log "Void Linux detected: Serein will be installed as an AppImage (no native repository)."
        warn "Void installs the unsigned upstream AppImage: authenticity rests on HTTPS to GitHub plus the same-release SHA256SUMS.txt (an integrity check only, not a publisher signature like the native GPG path)."
        INSTALL_CMD="void_install_appimage"
        ;;

    *)
        error "Distribution '$ID' is not automatically supported by this script. See packaging/repositories/README.md for manual instructions."
        ;;
esac

if [ "$MODE" = "appimage" ]; then
    success "Serein AppImage setup complete!"
else
    success "Repository configuration complete!"
fi
printf '\n'

# Prompt to install if interactive terminal is attached
DO_INSTALL="false"

# When run via `curl ... | sh`, stdin is the script itself. We can read from /dev/tty if available.
if [ -t 0 ]; then
    TTY_INPUT=1
elif ( : </dev/tty ) 2>/dev/null; then
    TTY_INPUT=1
else
    TTY_INPUT=0
fi

if [ "$TTY_INPUT" -eq 1 ]; then
    printf "%b?%b Would you like to install %bSerein%b now? [Y/n]: " "${PURPLE}" "${NC}" "${BOLD}" "${NC}"
    if [ -t 0 ]; then
        read -r answer || answer=n
    else
        read -r answer </dev/tty || answer=n
    fi
    case "$answer" in
        [nN][oO]|[nN])
            DO_INSTALL="false"
            ;;
        *)
            DO_INSTALL="true"
            ;;
    esac
fi

if [ "$DO_INSTALL" = "true" ]; then
    log "Installing Serein (${INSTALL_CMD})..."
    # Package managers also prompt for keys/transactions when the script is piped.
    if [ -t 0 ]; then
        $INSTALL_CMD
    else
        $INSTALL_CMD </dev/tty
    fi
    printf '\n'
    success "${BOLD}Serein installed successfully!${NC}"
    log "Launch it from your desktop application launcher or run ${BOLD}serein${NC}."
else
    if [ "$MODE" = "appimage" ]; then
        log "To install Serein later, re-run:"
        printf '\n    %b%s%b\n\n' "${CYAN}" "curl -fsSL $BASE_URL/setup.sh | sh" "${NC}"
    else
        log "To install Serein later, run:"
        printf '\n    %b%s%b\n\n' "${CYAN}" "$INSTALL_CMD" "${NC}"
    fi
fi
