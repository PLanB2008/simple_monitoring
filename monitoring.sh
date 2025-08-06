#!/usr/bin/env bash

set -euo pipefail

# --- Configuration ---
# Be sure to have a telegram.env file containing this
#BOT_TOKEN="12341234:LAFSDKN:ADSFN"
#CHAT_ID="12341234"
source telegram.env
DISK_USAGE_THRESHOLD=90
STATUS_DIR="/var/lib/healthbot-status"
mkdir -p "$STATUS_DIR"

# ----------------------

send_telegram() {
  local message="$1"
  curl -s -X POST "https://api.telegram.org/bot$BOT_TOKEN/sendMessage" \
    -d chat_id="$CHAT_ID" \
    -d text="$message" \
    -d parse_mode="Markdown" > /dev/null
}

has_alerted() {
  local key="$1"
  [[ -f "$STATUS_DIR/$key.status" ]]
}

mark_alerted() {
  local key="$1"
  touch "$STATUS_DIR/$key.status"
}

clear_alerted() {
  local key="$1"
  rm -f "$STATUS_DIR/$key.status"
}


check_updates() {
  local key="system_updates"

  # Get count of upgradable packages, ignoring phased updates
  if ! command -v unattended-upgrade &>/dev/null; then
    apt install -y unattended-upgrades
  fi

  # This lists ALL available updates, regardless of phasing
  updates=$(unattended-upgrade --dry-run --debug 2>&1 | grep "Checking" -A100 | grep "Inst " || true)

  if [[ -n "$updates" ]]; then
    if ! has_alerted "$key"; then
      local summary
      summary=$(echo "$updates" | awk '{print $2}' | paste -sd ', ')
      send_telegram "📦 *System updates available (incl. phased):*\`\`\`\n$summary\`\`\`"
      mark_alerted "$key"
    fi
  else
    if has_alerted "$key"; then
      send_telegram "✅ All system packages are up to date"
      clear_alerted "$key"
    fi
  fi
}

check_disk_usage() {
  while read -r line; do
    usage=$(echo "$line" | awk '{print $2}' | tr -d '%')
    mount=$(echo "$line" | awk '{print $3}')
    safe_mount=$(echo "$mount" | sed 's|/|_|g')
    key="disk_usage$safe_mount"
    if (( usage > DISK_USAGE_THRESHOLD )); then
      if ! has_alerted "$key"; then
        send_telegram "⚠️ Disk usage high on *$mount*: ${usage}% used"
        mark_alerted "$key"
      fi
    else
      if has_alerted "$key"; then
        send_telegram "✅ Disk usage normalized on *$mount*: now ${usage}% used"
        clear_alerted "$key"
      fi
    fi
  done < <(df -h --output=source,pcent,target | grep -v overlay | tail -n +2)
}

check_zfs_health() {
  if ! command -v zpool &>/dev/null; then return; fi
  local pool_status
  pool_status=$(zpool list -H -o name,health)
  while read -r name health; do
    local key="zfs_${name}"
    if [[ "$health" != "ONLINE" ]]; then
      if ! has_alerted "$key"; then
        send_telegram "🚨 ZFS pool *$name* is in *$health* state!"
        mark_alerted "$key"
      fi
    else
      if has_alerted "$key"; then
        send_telegram "✅ ZFS pool *$name* is now ONLINE"
        clear_alerted "$key"
      fi
    fi
  done <<< "$pool_status"
}

check_reboot_required() {
  local key="reboot_required"
  if [ -f /var/run/reboot-required ]; then
    if ! has_alerted "$key"; then
      send_telegram "🔁 *Reboot required* on $(hostname)!"
      mark_alerted "$key"
    fi
  else
    if has_alerted "$key"; then
      send_telegram "✅ Reboot requirement has cleared"
      clear_alerted "$key"
    fi
  fi
}

check_smart_status() {
  if ! command -v smartctl &>/dev/null; then return; fi
  for disk in /dev/sd?; do
    key="smart_$(basename "$disk")"
    if smartctl -H "$disk" &>/dev/null; then
      health=$(smartctl -H "$disk" | grep "SMART overall-health" | awk -F: '{print $2}' | xargs)
      if [[ "$health" != "PASSED" ]]; then
        if ! has_alerted "$key"; then
          send_telegram "💀 *SMART health issue on $disk:* $health"
          mark_alerted "$key"
        fi
      else
        if has_alerted "$key"; then
          send_telegram "✅ SMART status on *$disk* is now PASSED"
          clear_alerted "$key"
        fi
      fi
    fi
  done
}

# --- Run all checks ---
check_updates
check_disk_usage
check_zfs_health
check_reboot_required
check_smart_status
