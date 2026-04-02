#!/usr/bin/env bash
# ══════════════════════════════════════════════════════════════════════════════
#  NixOS VM Install Script
#
#  Automates NixOS installation from the minimal ISO:
#    - Disk partitioning (BIOS/UEFI auto-detected)
#    - Formatting (ext4 or btrfs)
#    - Optional second data disk
#    - Repo cloning + hardware config generation
#    - nixos-install
#
#  Usage:
#    sudo bash install.sh
#
#  Part 1 of the Scripting/Automation project.
# ══════════════════════════════════════════════════════════════════════════════

set -euo pipefail

# ── Globals ────────────────────────────────────────────────────────────────────

BOOT_MODE=""
TARGET_DISK=""
SWAP_SIZE="8"
FS_TYPE="ext4"
SECOND_DISK=""
SECOND_FS="ext4"
SECOND_LABEL="data"
SECOND_MOUNT="/data"
USE_SECOND_DISK=false
REPO_URL=""
REPO_BRANCH="master"
FLAKE_TARGET="vm-nixos-vd"

# Partition device paths (set after partitioning)
BOOT_PART=""
ROOT_PART=""
SWAP_PART=""

# Track state for cleanup
MOUNTED=false
SWAP_ON=false
SECOND_MOUNTED=false

# ── Colors ─────────────────────────────────────────────────────────────────────

setup_colors() {
  if [ -t 1 ]; then
    RED='\033[0;31m'
    GREEN='\033[0;32m'
    YELLOW='\033[1;33m'
    BLUE='\033[0;34m'
    BOLD='\033[1m'
    NC='\033[0m'
  else
    RED='' GREEN='' YELLOW='' BLUE='' BOLD='' NC=''
  fi
}

# ── Helpers ────────────────────────────────────────────────────────────────────

die() {
  echo -e "${RED}Error: $1${NC}" >&2
  exit 1
}

warn() {
  echo -e "${YELLOW}Warning: $1${NC}"
}

info() {
  echo -e "${BLUE}$1${NC}"
}

success() {
  echo -e "${GREEN}$1${NC}"
}

header() {
  echo ""
  echo -e "${BOLD}── $1 ──${NC}"
  echo ""
}

# Get partition device path (handles sda1 vs nvme0n1p1 naming)
get_partition() {
  local disk="$1" num="$2"
  if [[ "$disk" =~ [0-9]$ ]]; then
    echo "${disk}p${num}"
  else
    echo "${disk}${num}"
  fi
}

# Prompt with a default value. Usage: result=$(prompt "Question" "default")
prompt() {
  local question="$1" default="$2" reply
  if [ -n "$default" ]; then
    read -rp "$(echo -e "${BLUE}${question}${NC} [${default}]: ")" reply
    echo "${reply:-$default}"
  else
    read -rp "$(echo -e "${BLUE}${question}${NC}: ")" reply
    echo "$reply"
  fi
}

# ── Cleanup Trap ───────────────────────────────────────────────────────────────

cleanup() {
  if [ "${MOUNTED}" = true ] || [ "${SWAP_ON}" = true ] || [ "${SECOND_MOUNTED}" = true ]; then
    echo ""
    warn "Cleaning up mounts..."
    [ "${SECOND_MOUNTED}" = true ] && umount "/mnt${SECOND_MOUNT}" 2>/dev/null || true
    [ "${MOUNTED}" = true ] && umount -R /mnt 2>/dev/null || true
    [ "${SWAP_ON}" = true ] && swapoff /dev/disk/by-label/swap 2>/dev/null || true
  fi
}

trap cleanup EXIT

# ── Step Functions ─────────────────────────────────────────────────────────────

check_root() {
  if [ "$EUID" -ne 0 ]; then
    die "This script must be run as root. Use: sudo bash install.sh"
  fi
}

check_network() {
  header "Checking network"
  if ping -c1 -W3 github.com &>/dev/null; then
    success "Network connectivity OK"
  else
    die "No network connectivity. Configure networking first:\n  nmtui  (or)  systemctl start NetworkManager"
  fi
}

detect_boot_mode() {
  header "Detecting boot mode"
  if [ -d /sys/firmware/efi/efivars ] && [ -n "$(ls -A /sys/firmware/efi/efivars 2>/dev/null)" ]; then
    BOOT_MODE="uefi"
    success "Detected: UEFI"
  else
    BOOT_MODE="bios"
    success "Detected: BIOS (Legacy)"
  fi
}

select_disk() {
  header "Disk selection"

  # List physical disks (exclude loop, CD-ROM, and tiny disks)
  local disks=()
  while IFS= read -r line; do
    disks+=("$line")
  done < <(lsblk -dnpo NAME,SIZE,MODEL,TYPE | awk '$4 == "disk" { print $1, $2, $3 }')

  if [ ${#disks[@]} -eq 0 ]; then
    die "No disks found. Check your VM hardware configuration."
  fi

  echo "Available disks:"
  echo ""
  local i=1
  for disk in "${disks[@]}"; do
    echo "  ${i}) ${disk}"
    ((i++))
  done
  echo ""

  local choice
  if [ ${#disks[@]} -eq 1 ]; then
    choice=$(prompt "Only one disk found. Use it? (1)" "1")
  else
    choice=$(prompt "Select disk (number)" "1")
  fi

  # Validate choice
  if ! [[ "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -lt 1 ] || [ "$choice" -gt ${#disks[@]} ]; then
    die "Invalid selection: ${choice}"
  fi

  TARGET_DISK=$(echo "${disks[$((choice-1))]}" | awk '{print $1}')

  if [ ! -b "$TARGET_DISK" ]; then
    die "Device ${TARGET_DISK} does not exist"
  fi

  success "Selected: ${TARGET_DISK}"

  # Warn if not /dev/sda (GRUB is hardcoded to /dev/sda in boot.nix)
  if [ "$TARGET_DISK" != "/dev/sda" ]; then
    echo ""
    warn "Your NixOS config (modules/core/boot.nix) has GRUB set to /dev/sda."
    warn "After first boot, update boot.nix to point to ${TARGET_DISK} and rebuild."
  fi
}

configure_swap() {
  header "Swap configuration"

  local input
  input=$(prompt "Swap size in GB (0 to disable)" "8")

  if ! [[ "$input" =~ ^[0-9]+$ ]]; then
    die "Invalid swap size: ${input}. Enter a number (e.g., 8 or 0)."
  fi

  SWAP_SIZE="$input"

  if [ "$SWAP_SIZE" -eq 0 ]; then
    info "Swap: disabled"
  else
    success "Swap: ${SWAP_SIZE}GB"
  fi
}

select_filesystem() {
  header "Filesystem selection"

  echo "  1) ext4 (default — stable, well-tested)"
  echo "  2) btrfs (copy-on-write, snapshots)"
  echo ""

  local choice
  choice=$(prompt "Select filesystem (number)" "1")

  case "$choice" in
    1) FS_TYPE="ext4" ;;
    2) FS_TYPE="btrfs" ;;
    *) die "Invalid selection: ${choice}" ;;
  esac

  success "Filesystem: ${FS_TYPE}"
}

configure_second_disk() {
  header "Second data disk (optional)"

  local answer
  answer=$(prompt "Set up a second data disk?" "N")

  if [[ ! "$answer" =~ ^[Yy] ]]; then
    info "Skipping second disk"
    return
  fi

  USE_SECOND_DISK=true

  # List disks excluding the target disk
  local disks=()
  while IFS= read -r line; do
    local dev
    dev=$(echo "$line" | awk '{print $1}')
    [ "$dev" = "$TARGET_DISK" ] && continue
    disks+=("$line")
  done < <(lsblk -dnpo NAME,SIZE,MODEL,TYPE | awk '$4 == "disk" { print $1, $2, $3 }')

  if [ ${#disks[@]} -eq 0 ]; then
    warn "No additional disks found. Skipping."
    USE_SECOND_DISK=false
    return
  fi

  echo ""
  echo "Available disks:"
  echo ""
  local i=1
  for disk in "${disks[@]}"; do
    echo "  ${i}) ${disk}"
    ((i++))
  done
  echo ""

  local choice
  choice=$(prompt "Select second disk (number)" "1")

  if ! [[ "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -lt 1 ] || [ "$choice" -gt ${#disks[@]} ]; then
    die "Invalid selection: ${choice}"
  fi

  SECOND_DISK=$(echo "${disks[$((choice-1))]}" | awk '{print $1}')

  echo ""
  echo "  1) ext4"
  echo "  2) btrfs"
  echo ""
  local fs_choice
  fs_choice=$(prompt "Filesystem for second disk" "1")
  case "$fs_choice" in
    1) SECOND_FS="ext4" ;;
    2) SECOND_FS="btrfs" ;;
    *) die "Invalid selection: ${fs_choice}" ;;
  esac

  SECOND_LABEL=$(prompt "Disk label" "data")
  SECOND_MOUNT=$(prompt "Mount point" "/data")

  success "Second disk: ${SECOND_DISK} (${SECOND_FS}, label=${SECOND_LABEL}, mount=${SECOND_MOUNT})"
}

get_repo_config() {
  header "Repository configuration"

  info "For private repos, use HTTPS with a token:"
  info "  https://<token>@github.com/user/repo.git"
  info "Or SSH (if agent forwarding is set up):"
  info "  git@github.com:user/repo.git"
  echo ""

  while [ -z "$REPO_URL" ]; do
    REPO_URL=$(prompt "Repository URL" "")
    [ -z "$REPO_URL" ] && warn "Repository URL is required."
  done

  REPO_BRANCH=$(prompt "Branch" "${REPO_BRANCH}")
  FLAKE_TARGET=$(prompt "Flake target name" "${FLAKE_TARGET}")

  success "Repo: ${REPO_URL} (branch: ${REPO_BRANCH}, target: ${FLAKE_TARGET})"
}

show_summary() {
  header "Installation Summary"

  echo -e "  ${BOLD}Boot mode:${NC}    ${BOOT_MODE}"
  echo -e "  ${BOLD}Target disk:${NC}  ${TARGET_DISK}"
  echo -e "  ${BOLD}Filesystem:${NC}   ${FS_TYPE}"
  if [ "$SWAP_SIZE" -eq 0 ]; then
    echo -e "  ${BOLD}Swap:${NC}         disabled"
  else
    echo -e "  ${BOLD}Swap:${NC}         ${SWAP_SIZE}GB"
  fi
  if [ "$USE_SECOND_DISK" = true ]; then
    echo -e "  ${BOLD}Second disk:${NC}  ${SECOND_DISK} (${SECOND_FS}, label=${SECOND_LABEL}, mount=${SECOND_MOUNT})"
  else
    echo -e "  ${BOLD}Second disk:${NC}  none"
  fi
  echo -e "  ${BOLD}Repo URL:${NC}     ${REPO_URL}"
  echo -e "  ${BOLD}Branch:${NC}       ${REPO_BRANCH}"
  echo -e "  ${BOLD}Flake target:${NC} ${FLAKE_TARGET}"

  # Show partition layout
  echo ""
  echo -e "  ${BOLD}Partition layout:${NC}"
  if [ "$BOOT_MODE" = "uefi" ]; then
    echo "    1) ESP    512MB   fat32   label=boot"
    if [ "$SWAP_SIZE" -eq 0 ]; then
      echo "    2) Root   rest    ${FS_TYPE}    label=nixos"
    else
      echo "    2) Root   rest    ${FS_TYPE}    label=nixos"
      echo "    3) Swap   ${SWAP_SIZE}GB     swap    label=swap"
    fi
  else
    if [ "$SWAP_SIZE" -eq 0 ]; then
      echo "    1) Root   100%    ${FS_TYPE}    label=nixos"
    else
      echo "    1) Root   rest    ${FS_TYPE}    label=nixos"
      echo "    2) Swap   ${SWAP_SIZE}GB     swap    label=swap"
    fi
  fi
}

confirm_destructive() {
  echo ""
  echo -e "  ${RED}${BOLD}WARNING: This will ERASE ALL DATA on ${TARGET_DISK}${NC}"
  if [ "$USE_SECOND_DISK" = true ]; then
    echo -e "  ${RED}${BOLD}         AND on ${SECOND_DISK}${NC}"
  fi
  echo ""

  local confirm
  read -rp "$(echo -e "${RED}Type YES to continue: ${NC}")" confirm
  if [ "$confirm" != "YES" ]; then
    echo "Aborted."
    exit 0
  fi
}

partition_disk() {
  header "Partitioning ${TARGET_DISK}"

  if [ "$BOOT_MODE" = "uefi" ]; then
    parted "$TARGET_DISK" -- mklabel gpt
    parted "$TARGET_DISK" -- mkpart ESP fat32 1MB 512MB
    parted "$TARGET_DISK" -- set 1 esp on

    BOOT_PART=$(get_partition "$TARGET_DISK" 1)

    if [ "$SWAP_SIZE" -eq 0 ]; then
      parted "$TARGET_DISK" -- mkpart primary "$FS_TYPE" 512MB 100%
      ROOT_PART=$(get_partition "$TARGET_DISK" 2)
    else
      parted "$TARGET_DISK" -- mkpart primary "$FS_TYPE" 512MB "-${SWAP_SIZE}GB"
      parted "$TARGET_DISK" -- mkpart primary linux-swap "-${SWAP_SIZE}GB" 100%
      ROOT_PART=$(get_partition "$TARGET_DISK" 2)
      SWAP_PART=$(get_partition "$TARGET_DISK" 3)
    fi
  else
    parted "$TARGET_DISK" -- mklabel msdos

    if [ "$SWAP_SIZE" -eq 0 ]; then
      parted "$TARGET_DISK" -- mkpart primary "$FS_TYPE" 1MB 100%
      ROOT_PART=$(get_partition "$TARGET_DISK" 1)
    else
      parted "$TARGET_DISK" -- mkpart primary "$FS_TYPE" 1MB "-${SWAP_SIZE}GB"
      parted "$TARGET_DISK" -- mkpart primary linux-swap "-${SWAP_SIZE}GB" 100%
      ROOT_PART=$(get_partition "$TARGET_DISK" 1)
      SWAP_PART=$(get_partition "$TARGET_DISK" 2)
    fi
  fi

  success "Partitioning complete"
  info "Note: 'You may need to update /etc/fstab' from parted is safe to ignore."
}

format_partitions() {
  header "Formatting partitions"

  # Boot partition (UEFI only)
  if [ "$BOOT_MODE" = "uefi" ]; then
    info "Formatting ESP: ${BOOT_PART}"
    mkfs.fat -F 32 -n boot "$BOOT_PART"
  fi

  # Root partition
  info "Formatting root: ${ROOT_PART} (${FS_TYPE})"
  if [ "$FS_TYPE" = "ext4" ]; then
    mkfs.ext4 -L nixos "$ROOT_PART"
  elif [ "$FS_TYPE" = "btrfs" ]; then
    mkfs.btrfs -f -L nixos "$ROOT_PART"
  fi

  # Swap
  if [ "$SWAP_SIZE" -gt 0 ]; then
    info "Formatting swap: ${SWAP_PART}"
    mkswap -L swap "$SWAP_PART"
  fi

  success "Formatting complete"
}

mount_filesystems() {
  header "Mounting filesystems"

  mount /dev/disk/by-label/nixos /mnt
  MOUNTED=true

  if [ "$BOOT_MODE" = "uefi" ]; then
    mkdir -p /mnt/boot
    mount /dev/disk/by-label/boot /mnt/boot
  fi

  if [ "$SWAP_SIZE" -gt 0 ]; then
    swapon /dev/disk/by-label/swap
    SWAP_ON=true
  fi

  success "Filesystems mounted"
}

setup_second_disk() {
  if [ "$USE_SECOND_DISK" != true ]; then
    return
  fi

  header "Setting up second disk: ${SECOND_DISK}"

  # Single partition, full disk
  parted "$SECOND_DISK" -- mklabel gpt
  parted "$SECOND_DISK" -- mkpart primary "$SECOND_FS" 1MB 100%

  local part
  part=$(get_partition "$SECOND_DISK" 1)

  if [ "$SECOND_FS" = "ext4" ]; then
    mkfs.ext4 -L "$SECOND_LABEL" "$part"
  elif [ "$SECOND_FS" = "btrfs" ]; then
    mkfs.btrfs -f -L "$SECOND_LABEL" "$part"
  fi

  mkdir -p "/mnt${SECOND_MOUNT}"
  mount "/dev/disk/by-label/${SECOND_LABEL}" "/mnt${SECOND_MOUNT}"
  SECOND_MOUNTED=true

  success "Second disk ready at ${SECOND_MOUNT}"

  echo ""
  info "To make this mount persistent, add to hardware-configuration.nix after first boot:"
  echo ""
  echo "  fileSystems.\"${SECOND_MOUNT}\" = {"
  echo "    device = \"/dev/disk/by-label/${SECOND_LABEL}\";"
  echo "    fsType = \"${SECOND_FS}\";"
  echo "  };"
}

clone_repo() {
  header "Cloning repository"

  info "Installing git via nix-shell..."
  nix-shell -p git --run "git clone --branch ${REPO_BRANCH} ${REPO_URL} /mnt/etc/nixos" || \
    die "Git clone failed. Check your repo URL and authentication.\n  HTTPS: https://<token>@github.com/user/repo.git\n  SSH:   git@github.com:user/repo.git"

  success "Repository cloned to /mnt/etc/nixos"
}

generate_hardware_config() {
  header "Generating hardware configuration"

  # Generate to /tmp to avoid overwriting the cloned repo
  mkdir -p /tmp/nixos-hw
  nixos-generate-config --root /mnt --dir /tmp/nixos-hw

  local target_dir="/mnt/etc/nixos/hosts/${FLAKE_TARGET}"
  if [ ! -d "$target_dir" ]; then
    die "Flake target directory not found: hosts/${FLAKE_TARGET}/\n  Check that FLAKE_TARGET matches a directory in your repo."
  fi

  cp /tmp/nixos-hw/hardware-configuration.nix "${target_dir}/hardware-configuration.nix"

  success "Hardware config copied to hosts/${FLAKE_TARGET}/hardware-configuration.nix"
}

run_nixos_install() {
  header "Installing NixOS"

  info "This will build the system and prompt for a root password."
  echo ""

  nixos-install --flake "/mnt/etc/nixos#${FLAKE_TARGET}" || \
    die "nixos-install failed. Check the output above for errors.\n  Common fix: verify the flake target name (${FLAKE_TARGET}) exists in flake.nix."

  success "NixOS installation complete!"
}

prompt_reboot() {
  header "Installation finished"

  success "NixOS has been installed successfully."
  echo ""
  info "After reboot:"
  info "  1. Log in (default user/pass in your config, usually changeme)"
  info "  2. Change your password: passwd"
  info "  3. Set up SSH keys, secrets, and services"
  info "  4. See your repo's docs/STARTUP.md for full post-boot guide"

  if [ "$TARGET_DISK" != "/dev/sda" ]; then
    echo ""
    warn "Remember to update modules/core/boot.nix GRUB device to ${TARGET_DISK}"
  fi

  echo ""
  local answer
  answer=$(prompt "Reboot now?" "Y")

  if [[ "$answer" =~ ^[Yy] ]]; then
    # Disable cleanup trap — we're rebooting intentionally
    trap - EXIT
    umount -R /mnt 2>/dev/null || true
    [ "$SWAP_ON" = true ] && swapoff /dev/disk/by-label/swap 2>/dev/null || true
    reboot
  else
    info "Run 'reboot' when ready."
    # Disable cleanup trap — user chose to stay
    trap - EXIT
  fi
}

# ── Main ───────────────────────────────────────────────────────────────────────

main() {
  setup_colors

  echo ""
  echo -e "${BOLD}══════════════════════════════════════════════════════${NC}"
  echo -e "${BOLD}  NixOS VM Install Script${NC}"
  echo -e "${BOLD}══════════════════════════════════════════════════════${NC}"
  echo ""
  info "This script will partition a disk, clone your NixOS flake"
  info "repo, and run nixos-install. Run from the NixOS minimal ISO."

  check_root
  check_network
  detect_boot_mode
  select_disk
  configure_swap
  select_filesystem
  configure_second_disk
  get_repo_config
  show_summary
  confirm_destructive
  partition_disk
  format_partitions
  mount_filesystems
  setup_second_disk
  clone_repo
  generate_hardware_config
  run_nixos_install
  prompt_reboot
}

main "$@"
