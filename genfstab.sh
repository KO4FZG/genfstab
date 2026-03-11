#!/usr/bin/env bash
# genfstab - Generate /etc/fstab from currently mounted filesystems
# Inspired by Arch Linux's genfstab utility
# Usage: sudo bash genfstab.sh [-U] [-L] [-p] [root]

set -euo pipefail

VERSION="1.0.0"
SCRIPT_NAME="$(basename "$0")"

# ─── Colors ───────────────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
RESET='\033[0m'

# ─── Defaults ─────────────────────────────────────────────────────────────────
USE_UUID=0
USE_LABEL=0
SKIP_PSEUDO=1      # skip tmpfs/devtmpfs/sysfs/proc etc by default
PRINT_ONLY=0       # dry run: print to stdout instead of writing file
OUTPUT_FILE="/etc/fstab"
ROOT_PATH=""       # optional chroot root (e.g. /mnt)
BACKUP=1           # backup existing fstab before overwriting

# Pseudo/virtual filesystems to skip
PSEUDO_FS=(
    "sysfs" "proc" "devtmpfs" "devpts" "tmpfs" "securityfs"
    "cgroup" "cgroup2" "pstore" "efivarfs" "bpf" "debugfs"
    "tracefs" "hugetlbfs" "mqueue" "fusectl" "configfs"
    "ramfs" "overlay" "autofs" "rpc_pipefs" "nfsd"
)

# ─── Functions ────────────────────────────────────────────────────────────────

usage() {
    cat <<EOF
${BOLD}${CYAN}genfstab v${VERSION}${RESET} — Generate /etc/fstab from mounted filesystems

${BOLD}USAGE${RESET}
    sudo $SCRIPT_NAME [OPTIONS] [ROOT]

${BOLD}OPTIONS${RESET}
    -U          Identify filesystems by UUID (recommended)
    -L          Identify filesystems by LABEL (falls back to UUID if no label)
    -p          Include pseudo/virtual filesystems (tmpfs, proc, sysfs, etc.)
    -n          Dry run — print generated fstab to stdout, do not write file
    -o FILE     Output file (default: /etc/fstab)
    -B          Skip backup of existing fstab before overwriting
    -h          Show this help message
    -v          Show version

${BOLD}ARGUMENTS${RESET}
    ROOT        Optional root path prefix (e.g. /mnt for a chroot environment).
                Only mounts under ROOT will be included.

${BOLD}EXAMPLES${RESET}
    # Generate fstab using UUIDs (recommended)
    sudo $SCRIPT_NAME -U

    # Dry run — preview output without writing
    sudo $SCRIPT_NAME -U -n

    # Generate fstab for a system mounted at /mnt (e.g. after arch-chroot)
    sudo $SCRIPT_NAME -U /mnt

    # Include virtual filesystems
    sudo $SCRIPT_NAME -U -p

    # Write to a custom file
    sudo $SCRIPT_NAME -U -o /tmp/fstab.new

${BOLD}NOTES${RESET}
    - Run as root (or with sudo) to ensure access to all mount info.
    - A backup of the existing fstab is saved as fstab.bak before overwriting.
    - UUID identification is most reliable across reboots and drive changes.
EOF
}

err()  { echo -e "${RED}[ERROR]${RESET} $*" >&2; }
warn() { echo -e "${YELLOW}[WARN]${RESET}  $*" >&2; }
info() { echo -e "${GREEN}[INFO]${RESET}  $*" >&2; }

is_pseudo() {
    local fstype="$1"
    for pseudo in "${PSEUDO_FS[@]}"; do
        [[ "$fstype" == "$pseudo" ]] && return 0
    done
    return 1
}

# Escape special characters for fstab (spaces → \040)
fstab_escape() {
    printf '%s' "$1" | sed 's/ /\\040/g; s/\t/\\011/g'
}

get_uuid() {
    local device="$1"
    blkid -s UUID -o value "$device" 2>/dev/null || true
}

get_label() {
    local device="$1"
    blkid -s LABEL -o value "$device" 2>/dev/null || true
}

get_fstype() {
    local device="$1"
    blkid -s TYPE -o value "$device" 2>/dev/null || true
}

get_dump_pass() {
    local mountpoint="$1"
    local fstype="$2"
    # dump: 0 for most, 1 for root ext* filesystems
    # pass: 1 for root, 2 for other ext*/xfs/btrfs, 0 for others
    local dump=0
    local pass=0

    case "$fstype" in
        ext2|ext3|ext4|xfs|btrfs|f2fs)
            dump=0
            if [[ "$mountpoint" == "/" ]]; then
                pass=1
            else
                pass=2
            fi
            ;;
        vfat|fat|fat32|ntfs|exfat)
            dump=0
            pass=0
            ;;
        swap)
            dump=0
            pass=0
            ;;
        *)
            dump=0
            pass=0
            ;;
    esac

    echo "$dump $pass"
}

get_default_options() {
    local fstype="$1"
    local mountpoint="$2"

    case "$fstype" in
        vfat|fat|fat32)
            echo "defaults,umask=0022,codepage=437,iocharset=iso8859-1,shortname=mixed,errors=remount-ro"
            ;;
        ntfs|ntfs-3g)
            echo "defaults,uid=0,gid=0,umask=022,nofail"
            ;;
        exfat)
            echo "defaults,uid=0,gid=0,fmask=0022,dmask=0022"
            ;;
        swap)
            echo "defaults"
            ;;
        btrfs)
            echo "defaults,compress=zstd,space_cache=v2"
            ;;
        tmpfs)
            echo "defaults,size=512m"
            ;;
        *)
            echo "defaults"
            ;;
    esac
}

generate_fstab() {
    local output=""
    local root_prefix="${ROOT_PATH%/}"  # strip trailing slash

    # Header
    output+="# /etc/fstab: static file system information\n"
    output+="# Generated by genfstab v${VERSION} on $(date '+%Y-%m-%d %H:%M:%S')\n"
    output+="# See man fstab(5) for details.\n"
    output+="#\n"
    output+="# <file system>                            <mount point>  <type>   <options>                        <dump> <pass>\n"
    output+="\n"

    # Read /proc/mounts for current mount info
    while IFS=" " read -r device mountpoint fstype options _ _; do
        # Skip if ROOT_PATH set and mountpoint not under it
        if [[ -n "$root_prefix" ]]; then
            if [[ "$mountpoint" != "${root_prefix}"* ]]; then
                continue
            fi
            # Strip the root prefix from the mountpoint
            mountpoint="${mountpoint#${root_prefix}}"
            [[ -z "$mountpoint" ]] && mountpoint="/"
        fi

        # Skip pseudo filesystems unless -p flag given
        if [[ "$SKIP_PSEUDO" -eq 1 ]] && is_pseudo "$fstype"; then
            continue
        fi

        # Skip certain special mounts
        [[ "$device" == "none" || "$device" == "" ]] && continue
        [[ "$mountpoint" == "/proc"* || "$mountpoint" == "/sys"* || "$mountpoint" == "/dev"* ]] && \
            [[ "$SKIP_PSEUDO" -eq 1 ]] && continue

        # Determine the filesystem identifier
        local fs_id="$device"

        if [[ "$USE_UUID" -eq 1 ]] && [[ -b "$device" ]]; then
            local uuid
            uuid="$(get_uuid "$device")"
            if [[ -n "$uuid" ]]; then
                fs_id="UUID=$uuid"
            else
                warn "No UUID found for $device — using device path"
            fi
        elif [[ "$USE_LABEL" -eq 1 ]] && [[ -b "$device" ]]; then
            local label
            label="$(get_label "$device")"
            if [[ -n "$label" ]]; then
                fs_id="LABEL=$label"
            else
                local uuid
                uuid="$(get_uuid "$device")"
                if [[ -n "$uuid" ]]; then
                    fs_id="UUID=$uuid"
                    warn "No label for $device — falling back to UUID"
                fi
            fi
        fi

        # Detect actual fstype via blkid if /proc/mounts says "fuseblk" (e.g. ntfs)
        if [[ "$fstype" == "fuseblk" ]] && [[ -b "$device" ]]; then
            local detected
            detected="$(get_fstype "$device")"
            [[ -n "$detected" ]] && fstype="$detected"
        fi

        # Get dump/pass values
        local dump_pass
        dump_pass="$(get_dump_pass "$mountpoint" "$fstype")"
        local dump pass
        read -r dump pass <<< "$dump_pass"

        # Get sensible default options (preserve existing if already set)
        local fstab_opts="$options"
        # Normalize "rw" options that are implicit
        fstab_opts="${fstab_opts//,rw/}"
        fstab_opts="${fstab_opts#rw,}"
        [[ "$fstab_opts" == "rw" ]] && fstab_opts="defaults"
        [[ -z "$fstab_opts" ]] && fstab_opts="$(get_default_options "$fstype" "$mountpoint")"

        # Escape spaces in paths
        local esc_id esc_mp
        esc_id="$(fstab_escape "$fs_id")"
        esc_mp="$(fstab_escape "$mountpoint")"

        # Format: left-pad columns for readability
        output+="$(printf '%-44s %-14s %-8s %-32s %s %s\n' \
            "$esc_id" "$esc_mp" "$fstype" "$fstab_opts" "$dump" "$pass")\n"

    done < /proc/mounts

    printf '%b' "$output"
}

# ─── Argument Parsing ─────────────────────────────────────────────────────────

while getopts ":ULpno:Bhv" opt; do
    case "$opt" in
        U) USE_UUID=1 ;;
        L) USE_LABEL=1 ;;
        p) SKIP_PSEUDO=0 ;;
        n) PRINT_ONLY=1 ;;
        o) OUTPUT_FILE="$OPTARG" ;;
        B) BACKUP=0 ;;
        h) usage; exit 0 ;;
        v) echo "genfstab v${VERSION}"; exit 0 ;;
        :) err "Option -$OPTARG requires an argument."; exit 1 ;;
        \?) err "Unknown option: -$OPTARG"; usage; exit 1 ;;
    esac
done
shift $((OPTIND - 1))

# Optional positional arg: root path
if [[ $# -gt 0 ]]; then
    ROOT_PATH="$1"
    if [[ ! -d "$ROOT_PATH" ]]; then
        err "Root path '$ROOT_PATH' does not exist or is not a directory."
        exit 1
    fi
    info "Using root path: $ROOT_PATH"
fi

# Conflicting flags
if [[ "$USE_UUID" -eq 1 && "$USE_LABEL" -eq 1 ]]; then
    warn "-U and -L both set; UUID (-U) will take precedence."
    USE_LABEL=0
fi

# ─── Root Check ───────────────────────────────────────────────────────────────

if [[ "$EUID" -ne 0 && "$PRINT_ONLY" -eq 0 ]]; then
    err "Must run as root (or with sudo) to write $OUTPUT_FILE"
    err "For a dry run without writing, use: $SCRIPT_NAME -n"
    exit 1
fi

# ─── Main ─────────────────────────────────────────────────────────────────────

info "Scanning mounted filesystems..."
FSTAB_CONTENT="$(generate_fstab)"

if [[ "$PRINT_ONLY" -eq 1 ]]; then
    echo -e "${BOLD}${CYAN}# ── Generated fstab (dry run) ──────────────────────────────────────────${RESET}"
    printf '%s\n' "$FSTAB_CONTENT"
    exit 0
fi

# Backup existing fstab
if [[ -f "$OUTPUT_FILE" && "$BACKUP" -eq 1 ]]; then
    cp "$OUTPUT_FILE" "${OUTPUT_FILE}.bak"
    info "Backed up existing fstab to ${OUTPUT_FILE}.bak"
fi

# Write new fstab
printf '%s\n' "$FSTAB_CONTENT" > "$OUTPUT_FILE"
info "fstab written to ${OUTPUT_FILE}"

echo ""
echo -e "${BOLD}${GREEN}Done!${RESET} Review your new fstab:"
echo -e "  ${CYAN}cat ${OUTPUT_FILE}${RESET}"
echo ""
echo -e "${YELLOW}Test without rebooting:${RESET}"
echo -e "  ${CYAN}sudo mount -a${RESET}"
