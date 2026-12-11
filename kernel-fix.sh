#!/usr/bin/env bash
#
# kernel-fix.sh - Debian / Parrot kernel inventory and GRUB recovery helper
# No third-party dependencies. Run as root: sudo bash kernel-fix.sh
#
# Safety policy:
#   - Never removes or purges kernels.
#   - Never reboots automatically.
#   - Makes backups before changing GRUB configuration.
#   - One-time switching uses grub-reboot.
#   - Persistent anchoring uses GRUB's saved_entry mechanism.
#
set -Eeuo pipefail
IFS=$'\n\t'
# 022, not 077: update-initramfs, depmod and dpkg must create world-readable files.
# Our own state and log files are restricted explicitly.
umask 022

VERSION="0.2.0"
STATE_DIR="/var/lib/kernel-fix"
BACKUP_DIR="${STATE_DIR}/backups"
ANCHOR_STATE="${STATE_DIR}/anchor-state"
GRUB_DEFAULT_FILE="/etc/default/grub"
GRUB_CFG="/boot/grub/grub.cfg"
GRUB_ENV="/boot/grub/grubenv"
LOG_FILE="/var/log/kernel-fix.log"
BOOT_DIR="/boot"
MODULES_DIR="/lib/modules"

RED=$'\033[31m'; YELLOW=$'\033[33m'; GREEN=$'\033[32m'
BLUE=$'\033[34m'; RESET=$'\033[0m'; BOLD=$'\033[1m'

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG_FILE" >&2; }
info() { printf '%s\n' "$*"; }
ok() { printf '%s[ OK ]%s %s\n' "$GREEN" "$RESET" "$*"; }
warn() { printf '%s[WARN]%s %s\n' "$YELLOW" "$RESET" "$*"; }
bad() { printf '%s[FAIL]%s %s\n' "$RED" "$RESET" "$*"; }
die() { bad "$*"; exit 1; }

need_root() {
    [[ ${EUID:-$(id -u)} -eq 0 ]] || die "Run with sudo: sudo bash $0"
}
confirm() {
    local answer
    read -r -p "$1 [y/N] " answer
    [[ "$answer" =~ ^([yY]|[yY][eE][sS])$ ]]
}
have() { command -v "$1" >/dev/null 2>&1; }
contains() {
    local needle="$1" item
    shift
    for item in "$@"; do [[ "$item" == "$needle" ]] && return 0; done
    return 1
}

check_os() {
    [[ -r /etc/os-release ]] || die "Cannot identify operating system."
    # shellcheck disable=SC1091
    . /etc/os-release
    case "${ID:-}" in
        debian|parrot) ;;
        *) die "Unsupported distribution: ${ID:-unknown}. This build supports Debian and Parrot only." ;;
    esac
    ok "Supported OS: ${PRETTY_NAME:-$ID}"
}

init_dirs() {
    install -d -m 700 "$STATE_DIR" "$BACKUP_DIR"
    touch "$LOG_FILE"
    chmod 600 "$LOG_FILE"
}

version_sort() {
    # Input: newline-separated kernel release strings; output ascending Debian version order.
    sort -Vu
}

kernel_releases() {
    local f
    for f in "$BOOT_DIR"/vmlinuz-*; do
        [[ -e "$f" ]] || continue
        basename "$f" | sed 's/^vmlinuz-//'
    done | version_sort
}

kernel_package_for() {
    local rel="$1" pkg
    pkg=$(dpkg-query -S "/boot/vmlinuz-${rel}" 2>/dev/null | head -n1 | cut -d: -f1 || true)
    if [[ -z "$pkg" ]]; then
        pkg=$(dpkg-query -W -f='${binary:Package}\n' "linux-image-${rel}" 2>/dev/null | head -n1 || true)
    fi
    printf '%s' "$pkg"
}

package_status() {
    local pkg="$1"
    [[ -n "$pkg" ]] || { printf 'unknown'; return; }
    dpkg-query -W -f='${db:Status-Status}' "$pkg" 2>/dev/null || printf 'not-installed'
}

package_install_date() {
    local pkg="$1" date_line
    [[ -n "$pkg" && -r /var/log/dpkg.log ]] || { printf 'unknown'; return; }
    date_line=$(zgrep -hE " (install|upgrade) ${pkg//./\\.}(:[^ ]+)? " /var/log/dpkg.log* 2>/dev/null \
        | tail -n1 | awk '{print $1}')
    [[ -n "$date_line" ]] && printf '%s' "$date_line" || printf 'unknown'
}

grub_entries() {
    [[ -r "$GRUB_CFG" ]] || return 0
    # Print "selector<TAB>title". Entries inside a submenu get "submenu-id>entry-id",
    # which is the form grub-reboot and grub-set-default require.
    awk '
      function entry_id(line,   s) {
        if (!match(line, /(\$menuentry_id_option|--id)[ =]+\047[^\047]+\047/)) return ""
        s = substr(line, RSTART, RLENGTH - 1)
        sub(/^[^\047]*\047/, "", s)
        return s
      }
      /\{[[:space:]]*$/ {
        depth++
        sm[depth] = ""
        if ($0 ~ /^[[:space:]]*submenu[[:space:]]/) sm[depth] = entry_id($0)
        if ($0 ~ /^[[:space:]]*menuentry[[:space:]]/) {
          id = entry_id($0)
          split($0, q, "\047")
          if (id != "") {
            path = ""
            for (i = 1; i < depth; i++) if (sm[i] != "") path = path sm[i] ">"
            print path id "\t" q[2]
          }
        }
        next
      }
      /^[[:space:]]*\}[[:space:]]*$/ { if (depth > 0) depth-- }
    ' "$GRUB_CFG"
}

find_grub_id_for_kernel() {
    local rel="$1" id title
    while IFS=$'\t' read -r id title; do
        [[ "$title" == *"recovery mode"* ]] && continue
        if [[ "$title" == *"Linux ${rel}" || "$id" == *"gnulinux-${rel}-advanced-"* ]]; then
            printf '%s\n' "$id"
            return 0
        fi
    done < <(grub_entries)
    return 1
}

show_kernels() {
    local running latest nminus rel pkg status date initrd modules grubid marker
    running=$(uname -r)
    mapfile -t releases < <(kernel_releases)
    ((${#releases[@]})) || { warn "No ${BOOT_DIR}/vmlinuz-* kernel images found."; return; }
    latest="${releases[-1]}"
    nminus=""
    ((${#releases[@]} >= 2)) && nminus="${releases[-2]}"

    printf '\n%sInstalled kernel images%s\n' "$BOLD" "$RESET"
    printf '%-3s %-24s %-13s %-13s %-10s %-10s %s\n' "#" "VERSION" "INSTALLED" "PACKAGE" "INITRAMFS" "MODULES" "GRUB"
    printf '%s\n' "------------------------------------------------------------------------------------------------"
    local i=0
    for rel in "${releases[@]}"; do
        ((i+=1))
        pkg=$(kernel_package_for "$rel")
        status=$(package_status "$pkg")
        date=$(package_install_date "$pkg")
        [[ -e "${BOOT_DIR}/initrd.img-${rel}" ]] && initrd="present" || initrd="MISSING"
        [[ -d "${MODULES_DIR}/${rel}" ]] && modules="present" || modules="MISSING"
        grubid=$(find_grub_id_for_kernel "$rel" 2>/dev/null || true)
        [[ -n "$grubid" ]] && grub="found" || grub="not found"
        [[ -r "$GRUB_CFG" ]] || grub="unreadable"
        marker=""
        [[ "$rel" == "$running" ]] && marker="CURRENT"
        [[ -n "$nminus" && "$rel" == "$nminus" ]] && marker="${marker:+$marker,}N-1"
        [[ "$rel" == "$latest" ]] && marker="${marker:+$marker,}LATEST"
        printf '%-3s %-24s %-13s %-13s %-10s %-10s %s %s\n' \
            "$i" "$rel" "$date" "${status:0:13}" "$initrd" "$modules" "$grub" "$marker"
    done
    printf '\nRunning kernel: %s\nLatest image:   %s\nN-1 image:      %s\n' \
        "$running" "$latest" "${nminus:-not available}"
    if [[ -r "$GRUB_ENV" ]] && have grub-editenv; then
        printf 'GRUB environment: '
        grub-editenv "$GRUB_ENV" list 2>/dev/null | grep '^saved_entry=' || printf 'no saved_entry\n'
    fi
}

show_current() {
    local running pkg
    running=$(uname -r)
    pkg=$(kernel_package_for "$running")
    printf '\n%sCurrent (running) kernel%s\n' "$BOLD" "$RESET"
    printf '  Release:      %s\n' "$running"
    printf '  Build:        %s\n' "$(uname -v)"
    printf '  Package:      %s (%s)\n' "${pkg:-unknown}" "$(package_status "$pkg")"
    printf '  Command line: %s\n' "$(cat /proc/cmdline)"
}

show_latest() {
    local running latest arch candidate
    running=$(uname -r)
    mapfile -t releases < <(kernel_releases)
    ((${#releases[@]})) || { warn "No kernel images found in ${BOOT_DIR}."; return; }
    latest="${releases[-1]}"
    printf '\n%sLatest kernel%s\n' "$BOLD" "$RESET"
    printf '  Latest installed: %s\n' "$latest"
    if [[ "$latest" == "$running" ]]; then
        ok "You are running the latest installed kernel."
    else
        warn "Running ${running}, which is not the latest installed kernel."
    fi
    if have apt-cache; then
        arch=$(dpkg --print-architecture)
        candidate=$(LC_ALL=C apt-cache policy "linux-image-${arch}" 2>/dev/null | awk '/Candidate:/ {print $2}')
        printf '  Repository candidate (linux-image-%s): %s\n' "$arch" "${candidate:-unknown}"
        info "  Based on the last 'apt update'; backports may offer newer versions."
    fi
}

# Every release that has an image, a module directory or a linux-image package.
all_releases() {
    {
        kernel_releases
        local d
        for d in "$MODULES_DIR"/*/; do
            [[ -d "$d" ]] && basename "$d"
        done
        dpkg-query -W -f='${db:Status-Status} ${Package}\n' 'linux-image-[0-9]*' 2>/dev/null \
            | awk '$1 != "not-installed" && $1 != "config-files" && $2 !~ /-(dbg|dbgsym|unsigned)$/ {sub(/^linux-image-/, "", $2); print $2}'
    } | version_sort
}

# Print one line per problem found for a release. No output means healthy.
kernel_problems() {
    local rel="$1" pkg status module
    pkg=$(kernel_package_for "$rel")
    status=$(package_status "$pkg")

    if [[ ! -e "${BOOT_DIR}/vmlinuz-${rel}" ]]; then
        if [[ "$status" == "unknown" || "$status" == "not-installed" || "$status" == "config-files" ]]; then
            echo "leftover module directory: no kernel image or installed package"
            return 0
        fi
        echo "kernel image missing from ${BOOT_DIR}"
    fi
    [[ "$status" == "installed" ]] || echo "package state is '${status}' (${pkg:-no owning package})"
    # A kernel is split over several packages; any of them can be left half done.
    local part part_status
    for part in "linux-image-${rel}" "linux-binary-${rel}" "linux-modules-${rel}" "linux-headers-${rel}"; do
        [[ "$part" == "$pkg" ]] && continue
        part_status=$(dpkg-query -W -f='${db:Status-Status}' "$part" 2>/dev/null || true)
        case "$part_status" in
            half-configured|half-installed|unpacked|triggers-awaited|triggers-pending)
                echo "package state is '${part_status}' (${part})" ;;
        esac
    done
    [[ -s "${BOOT_DIR}/initrd.img-${rel}" ]] || echo "initramfs missing or empty"
    [[ -e "${BOOT_DIR}/config-${rel}" ]] || echo "kernel config file missing"
    if [[ ! -d "${MODULES_DIR}/${rel}" ]]; then
        echo "modules directory missing"
    elif [[ ! -s "${MODULES_DIR}/${rel}/modules.dep" ]]; then
        echo "module dependency index (modules.dep) missing or empty"
    fi
    if [[ -r "$GRUB_CFG" ]] && ! find_grub_id_for_kernel "$rel" >/dev/null; then
        echo "no GRUB menu entry"
    fi
    if have dkms; then
        # A DKMS module installed for any kernel should be installed for this one too.
        local dkms_out
        dkms_out=$(dkms status 2>/dev/null || true)
        while read -r module; do
            [[ -n "$module" ]] || continue
            awk -F'[,:] *' -v m="$module" -v r="$rel" \
                '$1 == m && $2 == r && /: *installed/ {found=1} END {exit !found}' <<<"$dkms_out" \
                || echo "DKMS module ${module} not installed"
        done < <(awk -F'[,:] *' '/: *installed/ {print $1}' <<<"$dkms_out" | sort -u)
    fi
}

show_misconfigured() {
    local rel problems line count=0
    printf '\n%sMisconfigured kernels%s\n' "$BOLD" "$RESET"
    [[ -r "$GRUB_CFG" ]] || warn "Cannot read ${GRUB_CFG}; skipping GRUB entry checks."
    mapfile -t found < <(all_releases)
    for rel in "${found[@]}"; do
        problems=$(kernel_problems "$rel")
        [[ -n "$problems" ]] || continue
        ((count+=1))
        bad "$rel"
        while IFS= read -r line; do printf '       - %s\n' "$line"; done <<<"$problems"
    done
    ((count)) || ok "No problems found in ${#found[@]} kernel(s)."
}

# Turn a list number into its release; anything else is returned unchanged.
resolve_choice() {
    local choice="$1"
    shift
    local list=("$@")
    if [[ "$choice" =~ ^[1-9][0-9]*$ ]] && ((choice <= ${#list[@]})); then
        printf '%s' "${list[choice-1]}"
    else
        printf '%s' "$choice"
    fi
}

configure_kernel() {
    local rel pkg status problems reinstall=0 mode i headers=""
    show_misconfigured
    mapfile -t found < <(all_releases)
    printf '\nAvailable releases:\n'
    for i in "${!found[@]}"; do printf '  %2d) %s\n' "$((i+1))" "${found[i]}"; done
    read -r -p "Kernel number or release to configure (blank to cancel): " rel
    [[ -n "$rel" ]] || return 0
    rel=$(resolve_choice "$rel" "${found[@]}")
    contains "$rel" "${found[@]}" || die "Unknown release."
    pkg=$(kernel_package_for "$rel")
    status=$(package_status "$pkg")
    problems=$(kernel_problems "$rel")
    if [[ "$problems" == leftover* ]]; then
        die "${rel} has only leftover modules; there is no kernel to configure. Nothing changed."
    fi
    [[ -n "$pkg" ]] || die "No package owns ${rel} (custom build?). Configure it with its own build tooling."
    [[ -e "${BOOT_DIR}/vmlinuz-${rel}" && -d "${MODULES_DIR}/${rel}" \
        && -e "${BOOT_DIR}/config-${rel}" && "$status" == "installed" ]] || reinstall=1
    [[ -s "${BOOT_DIR}/initrd.img-${rel}" ]] && mode="-u" || mode="-c"
    for cmd in depmod update-initramfs update-grub; do
        have "$cmd" || die "${cmd} not found."
    done

    # DKMS can only build modules when the matching headers are present.
    if have dkms && [[ "$problems" == *"DKMS module"* && ! -e "${MODULES_DIR}/${rel}/build/Makefile" ]]; then
        if apt-cache show "linux-headers-${rel}" >/dev/null 2>&1; then
            headers="linux-headers-${rel}"
        else
            warn "linux-headers-${rel} is not available from apt, so DKMS modules cannot be built for this kernel."
        fi
    fi

    printf '\nPlan for %s:\n' "$rel"
    info "  - dpkg --configure -a"
    ((reinstall)) && info "  - apt-get install --reinstall ${pkg}"
    info "  - depmod ${rel}"
    [[ -n "$headers" ]] && info "  - apt-get install ${headers}"
    have dkms && info "  - dkms autoinstall -k ${rel}"
    info "  - update-initramfs ${mode} -k ${rel}"
    info "  - update-grub"
    df -h "$BOOT_DIR"
    confirm "Apply this plan?" || return 0

    backup_grub_state >/dev/null
    # On a broken kernel this often fails until the steps below are done, so carry on.
    dpkg --configure -a || warn "Some packages could not be configured yet; will retry after repairs."
    if ((reinstall)); then
        apt-get install --reinstall "$pkg" || warn "Reinstall of ${pkg} failed; continuing with repairs."
    fi
    if [[ -n "$headers" ]]; then
        apt-get install "$headers" || warn "Could not install ${headers}."
    fi
    depmod "$rel"
    if have dkms; then
        dkms autoinstall -k "$rel" || warn "DKMS build failed; check that linux-headers-${rel} is installed."
    fi
    # An empty initramfs must be removed before it can be created again.
    if [[ "$mode" == "-c" ]]; then rm -f "${BOOT_DIR}/initrd.img-${rel}"; fi
    # The reinstall step may already have created it.
    [[ -s "${BOOT_DIR}/initrd.img-${rel}" ]] && mode="-u"
    update-initramfs "$mode" -k "$rel"
    dpkg --configure -a || warn "Packages are still not fully configured; read the dpkg errors above."
    grub_update

    problems=$(kernel_problems "$rel")
    if [[ -z "$problems" ]]; then
        ok "${rel} is properly configured."
    else
        warn "Problems remain for ${rel}:"
        printf '%s\n' "$problems"
    fi
    log "Ran configure for kernel: $rel"
}

health_check() {
    local running
    running=$(uname -r)
    printf '\n%sSystem health checks%s\n' "$BOLD" "$RESET"
    [[ -s "$GRUB_CFG" ]] && ok "GRUB configuration exists" || bad "GRUB configuration missing/empty"
    [[ -d "/lib/modules/${running}" ]] && ok "Running kernel modules directory exists" || bad "Running kernel modules directory missing"
    [[ -e "/boot/vmlinuz-${running}" ]] && ok "Running kernel image exists in /boot" || warn "Running kernel image not found in /boot"
    [[ -e "/boot/initrd.img-${running}" ]] && ok "Running kernel initramfs exists" || warn "Running kernel initramfs missing"
    if have dpkg; then
        if [[ -z "$(dpkg --audit 2>/dev/null)" ]]; then ok "dpkg reports no partially configured packages"; else warn "dpkg reports package configuration problems (see dpkg --audit)"; fi
    fi
    if have dkms; then
        printf '\nDKMS status:\n'
        dkms status 2>&1 | sed 's/^/  /' || true
    else
        info "DKMS is not installed; skipping DKMS check."
    fi
    printf '\nRecent kernel errors from this boot:\n'
    if have journalctl; then
        journalctl -b -k -p err..alert --no-pager -n 35 2>/dev/null || true
    else
        info "journalctl unavailable."
    fi
    printf '\nPrevious boot kernel errors (if persistent journal exists):\n'
    if have journalctl; then
        journalctl -b -1 -k -p err..alert --no-pager -n 35 2>/dev/null || true
    fi
}

system_snapshot() {
    local stamp out
    stamp=$(date '+%Y%m%d-%H%M%S')
    out="${BACKUP_DIR}/diagnostics-${stamp}.txt"
    {
        echo "kernel-fix $VERSION diagnostic snapshot"
        date -Is
        echo; echo "=== OS ==="; cat /etc/os-release
        echo; echo "=== RUNNING KERNEL ==="; uname -a
        echo; echo "=== CPU ==="; lscpu
        echo; echo "=== KERNEL IMAGES ==="; ls -lh /boot/vmlinuz-* /boot/initrd.img-* 2>&1
        echo; echo "=== MODULE DIRECTORIES ==="; ls -ld /lib/modules/* 2>&1
        echo; echo "=== DKMS ==="; dkms status 2>&1 || true
        echo; echo "=== DPKG AUDIT ==="; dpkg --audit 2>&1 || true
        echo; echo "=== MOUNTS ==="; findmnt
        echo; echo "=== DISK SPACE ==="; df -hT
        echo; echo "=== CURRENT BOOT KERNEL ERRORS ==="; journalctl -b -k -p err..alert --no-pager 2>&1 || true
        echo; echo "=== PREVIOUS BOOT KERNEL ERRORS ==="; journalctl -b -1 -k -p err..alert --no-pager 2>&1 || true
        echo; echo "=== APT HISTORY ==="; tail -n 150 /var/log/apt/history.log 2>&1 || true
        echo; echo "=== DPKG LOG ==="; tail -n 200 /var/log/dpkg.log 2>&1 || true
    } > "$out"
    chmod 600 "$out"
    ok "Diagnostic report saved: $out"
}

backup_grub_state() {
    local stamp dest
    stamp=$(date '+%Y%m%d-%H%M%S')
    dest="${BACKUP_DIR}/grub-before-${stamp}"
    install -d -m 700 "$dest"
    [[ -f "$GRUB_DEFAULT_FILE" ]] && cp -a "$GRUB_DEFAULT_FILE" "$dest/grub.default"
    [[ -f "$GRUB_ENV" ]] && cp -a "$GRUB_ENV" "$dest/grubenv"
    printf '%s\n' "$dest"
}

grub_update() {
    have update-grub || die "update-grub not found."
    update-grub || return 1
    [[ -s "$GRUB_CFG" ]] || { bad "GRUB configuration was not generated."; return 1; }
}

# Sets SELECTED_RELEASE and SELECTED_GRUB_ID. Do not call in a subshell.
select_kernel() {
    local rel id
    mapfile -t releases < <(kernel_releases)
    ((${#releases[@]})) || die "No installed kernel images found."
    show_kernels
    read -r -p "Kernel number (# column) or release: " rel
    rel=$(resolve_choice "$rel" "${releases[@]}")
    contains "$rel" "${releases[@]}" || die "That release is not in the installed kernel image list."
    [[ -s "${BOOT_DIR}/initrd.img-${rel}" ]] || die "Refusing: initramfs for ${rel} is missing."
    [[ -d "${MODULES_DIR}/${rel}" ]] || die "Refusing: modules for ${rel} are missing."
    id=$(find_grub_id_for_kernel "$rel" 2>/dev/null || true)
    [[ -n "$id" ]] || die "Cannot identify an exact GRUB menuentry ID for ${rel}. No changes made."
    SELECTED_RELEASE="$rel"
    SELECTED_GRUB_ID="$id"
}

switch_once() {
    local rel id
    select_kernel
    rel="$SELECTED_RELEASE"; id="$SELECTED_GRUB_ID"
    have grub-reboot || die "grub-reboot not found."
    have grub-editenv || die "grub-editenv not found."
    info "One-time target: $rel"
    info "GRUB entry ID: $id"
    warn "This schedules one boot only. It does not change the persistent default."
    confirm "Schedule this kernel for the next boot?" || return 0
    grub-reboot "$id"
    grub-editenv "$GRUB_ENV" list | grep -F "next_entry=${id}" >/dev/null \
        || die "Could not verify next_entry in GRUB environment. Check firmware/GRUB configuration."
    ok "Next boot scheduled for $rel. Reboot manually when ready."
    log "Scheduled one-time boot: $rel ($id)"
}

read_grub_var() {
    local key="$1"
    awk -v key="$key" '
      $0 ~ "^[[:space:]]*" key "=" {
        sub("^[[:space:]]*" key "=", "")
        gsub(/^'\''|'\''$/, "")
        print
        exit
      }' "$GRUB_DEFAULT_FILE" 2>/dev/null
}

anchor_kernel() {
    local rel id backup original_default original_saved
    [[ ! -e "$ANCHOR_STATE" ]] || die "An anchor is already recorded. Unanchor it before creating another."
    select_kernel
    rel="$SELECTED_RELEASE"; id="$SELECTED_GRUB_ID"
    have grub-set-default || die "grub-set-default not found."
    have grub-editenv || die "grub-editenv not found."
    [[ -w "$(dirname "$GRUB_ENV")" ]] || die "$(dirname "$GRUB_ENV") is not writable."
    backup=$(backup_grub_state)
    original_default=$(read_grub_var GRUB_DEFAULT)
    original_saved=$(grub-editenv "$GRUB_ENV" list 2>/dev/null | sed -n 's/^saved_entry=//p' | head -n1)
    {
        printf 'target_release=%q\n' "$rel"
        printf 'target_id=%q\n' "$id"
        printf 'backup_dir=%q\n' "$backup"
        printf 'original_default=%q\n' "$original_default"
        printf 'original_saved=%q\n' "$original_saved"
        printf 'created_at=%s\n' "$(date -Is)"
    } > "${ANCHOR_STATE}.tmp"
    chmod 600 "${ANCHOR_STATE}.tmp"
    mv "${ANCHOR_STATE}.tmp" "$ANCHOR_STATE"

    info "This will make $rel the persistent GRUB default."
    warn "New kernels may still install, but should not replace this saved default."
    warn "This does NOT prevent package tools or autoremove from removing the anchored kernel."
    confirm "Apply persistent kernel anchor?" || { rm -f "$ANCHOR_STATE"; return 0; }

    cp -a "$GRUB_DEFAULT_FILE" "${backup}/grub.default.pre-anchor"
    if grep -q '^[[:space:]]*GRUB_DEFAULT=' "$GRUB_DEFAULT_FILE"; then
        sed -i 's/^[[:space:]]*GRUB_DEFAULT=.*/GRUB_DEFAULT=saved/' "$GRUB_DEFAULT_FILE"
    else
        printf '\nGRUB_DEFAULT=saved\n' >> "$GRUB_DEFAULT_FILE"
    fi
    if grep -q '^[[:space:]]*GRUB_SAVEDEFAULT=' "$GRUB_DEFAULT_FILE"; then
        sed -i 's/^[[:space:]]*GRUB_SAVEDEFAULT=.*/GRUB_SAVEDEFAULT=false/' "$GRUB_DEFAULT_FILE"
    else
        printf 'GRUB_SAVEDEFAULT=false\n' >> "$GRUB_DEFAULT_FILE"
    fi

    if ! grub_update; then
        cp -a "${backup}/grub.default.pre-anchor" "$GRUB_DEFAULT_FILE"
        update-grub || true
        rm -f "$ANCHOR_STATE"
        die "GRUB update failed. Original configuration restored where possible."
    fi
    grub-set-default "$id"
    grub-editenv "$GRUB_ENV" list | grep -F "saved_entry=${id}" >/dev/null \
        || die "Anchor verification failed. State and backup retained; inspect GRUB manually."
    ok "Anchored $rel as persistent GRUB default."
    log "Anchored kernel: $rel ($id)"
}

unanchor_kernel() {
    local backup original_saved original_default
    [[ -f "$ANCHOR_STATE" ]] || die "No kernel-fix anchor state found."
    # shellcheck disable=SC1090
    source "$ANCHOR_STATE"
    backup="${backup_dir:-}"
    [[ -n "$backup" && -f "${backup}/grub.default.pre-anchor" ]] \
        || die "Original GRUB configuration backup is missing. Refusing to guess."
    original_saved="${original_saved:-}"
    original_default="${original_default:-}"
    warn "This restores the GRUB configuration captured before kernel-fix anchored the kernel."
    confirm "Restore the original GRUB default and saved entry?" || return 0

    cp -a "${backup}/grub.default.pre-anchor" "$GRUB_DEFAULT_FILE"
    if ! grub_update; then
        bad "Could not regenerate GRUB configuration. Backup retained; anchor state retained."
        return 1
    fi
    if [[ -n "$original_saved" ]]; then
        grub-set-default "$original_saved"
        grub-editenv "$GRUB_ENV" list | grep -F "saved_entry=${original_saved}" >/dev/null \
            || die "Original saved entry could not be verified."
    else
        grub-editenv "$GRUB_ENV" unset saved_entry
    fi
    rm -f "$ANCHOR_STATE"
    ok "Original GRUB configuration/default restored."
    log "Unanchored; restored pre-anchor GRUB default."
}

performance_snapshot() {
    printf '\n%sPerformance / boot snapshot%s\n' "$BOLD" "$RESET"
    printf 'Kernel: '; uname -r
    if have systemd-analyze; then systemd-analyze time 2>&1 || true; fi
    printf '\nCPU frequency scaling:\n'
    for f in /sys/devices/system/cpu/cpu0/cpufreq/scaling_{driver,governor,min_freq,max_freq}; do
        [[ -r "$f" ]] && printf '  %s: %s\n' "$(basename "$f")" "$(cat "$f")"
    done
    printf '\nKernel command line:\n'; cat /proc/cmdline
    printf '\nRecent kernel warnings/errors:\n'
    journalctl -b -k -p warning..alert --no-pager -n 80 2>/dev/null || true
    printf '\nDisk usage:\n'; df -hT / /boot 2>/dev/null || df -hT
}

repair_menu() {
    local choice
    while true; do
        cat <<'MENU'

Repair actions (each requires confirmation)
  1) Rebuild initramfs for a selected installed kernel
  2) Reconfigure pending dpkg packages
  3) Rebuild DKMS modules for a selected installed kernel
  4) Regenerate GRUB configuration
  0) Back
MENU
        read -r -p "Choose: " choice
        case "$choice" in
            1)
                mapfile -t releases < <(kernel_releases)
                show_kernels
                read -r -p "Exact kernel release: " rel
                contains "$rel" "${releases[@]}" || { warn "Unknown release."; continue; }
                have update-initramfs || { warn "update-initramfs unavailable."; continue; }
                confirm "Run update-initramfs -u -k '$rel'?" && update-initramfs -u -k "$rel"
                ;;
            2)
                have dpkg || { warn "dpkg unavailable."; continue; }
                confirm "Run dpkg --configure -a?" && dpkg --configure -a
                ;;
            3)
                have dkms || { warn "DKMS is not installed."; continue; }
                mapfile -t releases < <(kernel_releases)
                show_kernels
                read -r -p "Exact kernel release: " rel
                contains "$rel" "${releases[@]}" || { warn "Unknown release."; continue; }
                confirm "Run dkms autoinstall -k '$rel'?" && dkms autoinstall -k "$rel"
                ;;
            4)
                confirm "Run update-grub?" && grub_update
                ;;
            0) return ;;
            *) warn "Invalid choice." ;;
        esac
    done
}

run_action() {
    # Run in a subshell so a failed action returns to the menu instead of quitting.
    local rc
    set +e
    ( set -e; "$@" )
    rc=$?
    set -e
    ((rc == 0)) || warn "Action did not complete (exit ${rc})."
}

main_menu() {
    local choice
    while true; do
        printf '\n%s%s kernel-fix.sh v%s %s\n' "$BOLD" "$BLUE" "$VERSION" "$RESET"
        printf 'Running kernel: %s\n' "$(uname -r)"
        if [[ -f "$ANCHOR_STATE" ]]; then
            # shellcheck disable=SC1090
            source "$ANCHOR_STATE"
            printf '%sAnchored: %s%s\n' "$GREEN" "${target_release:-unknown}" "$RESET"
        fi
        cat <<'MENU'
   1) List all installed kernels
   2) Show current kernel
   3) Show latest kernel
   4) Show misconfigured kernels
   5) Configure a kernel properly (repair)
   6) Kernel health checks
   7) Performance and boot snapshot
   8) Export full diagnostic report
   9) Switch kernel for next boot (one-time)
  10) Anchor selected kernel (persistent GRUB default)
  11) Unanchor (restore original pre-anchor GRUB default)
  12) Individual repair actions
   0) Exit
MENU
        read -r -p "Choose: " choice || exit 0
        case "$choice" in
            1) run_action show_kernels ;;
            2) run_action show_current ;;
            3) run_action show_latest ;;
            4) run_action show_misconfigured ;;
            5) run_action configure_kernel ;;
            6) run_action health_check ;;
            7) run_action performance_snapshot ;;
            8) run_action system_snapshot ;;
            9) run_action switch_once ;;
            10) run_action anchor_kernel ;;
            11) run_action unanchor_kernel ;;
            12) run_action repair_menu ;;
            0) exit 0 ;;
            *) warn "Invalid choice." ;;
        esac
    done
}

# Skip startup when sourced (for testing individual functions).
[[ "${BASH_SOURCE[0]}" == "$0" ]] || return 0

need_root
check_os
init_dirs
main_menu
