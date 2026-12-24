#!/usr/bin/env bash
# Mirror the Secret Service *session* collection to a persistent TSV and back.
#
# gnome-keyring's session collection is in-memory only, so credentials written by
# dsh-ssh (and anything else using org.freedesktop.secrets) vanish on restart.
# gnome-keyring will not create a file-backed keyring headlessly (--login never
# writes one, CreateCollection needs an interactive agent, and the master-password
# methods are advertised but unimplemented), so we close the gap by mirroring:
#
#   dump     read every item in the session collection into the backup TSV
#   restore  re-create every record from the backup TSV into the session collection
#   watch    loop `dump` every N seconds to capture mid-boot writes
#
# The backup lives under $HOME/.local/share/keyrings/, on the persistent /workspace
# bind mount, so it survives both restarts and container recreates.
#
# Backup line format (TAB-separated):  <base64(attrs)>  <base64(secret)>
#   attrs = each item attribute as "key\x1fvalue", one pair per line, base64'd.
#   This is schema-agnostic: whatever attributes a writer used (service/username,
#   service/account, ...) are preserved verbatim and replayed on restore.
set -u

DEST=org.freedesktop.secrets
SVC=/org/freedesktop/secrets
BACKUP="${HOME}/.local/share/keyrings/dsh-secrets.tsv"
US=$'\x1f'

session_collection() {
  gdbus call --session --dest "$DEST" --object-path "$SVC" \
    --method org.freedesktop.DBus.Properties.Get \
    org.freedesktop.Secret.Service Collections 2>/dev/null \
    | grep -oE '/org/freedesktop/secrets/collection/session' | head -1
}

# Parse a gdbus Attributes repr like {'service': 'x', 'username': 'y'} into
# "key\x1fvalue" lines on stdout.
parse_attrs() {
  printf '%s' "$1" | grep -oE "'[^']*': '[^']*'" | while IFS= read -r m; do
    k="${m#\'}"; k="${k%%\'*}"
    rest="${m#*\': \'}"; v="${rest%\'*}"
    printf '%s%s%s\n' "$k" "$US" "$v"
  done
}

dump() {
  local col items tmp p attrs pairs val b64p b64v
  col="$(session_collection)"; [ -n "$col" ] || return 0
  items="$(gdbus call --session --dest "$DEST" --object-path "$col" \
    --method org.freedesktop.DBus.Properties.Get \
    org.freedesktop.Secret.Collection Items 2>/dev/null)"
  tmp="${BACKUP}.tmp"; : > "$tmp"
  for p in $(printf '%s' "$items" | grep -oE '/org/freedesktop/secrets/collection/session/[0-9]+'); do
    attrs="$(gdbus call --session --dest "$DEST" --object-path "$p" \
      --method org.freedesktop.DBus.Properties.Get \
      org.freedesktop.Secret.Item Attributes 2>/dev/null)"
    pairs="$(parse_attrs "$attrs")"
    [ -n "$pairs" ] || continue
    # build lookup args and fetch the secret value
    local -a largs=()
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      largs+=("${line%%"$US"*}" "${line#*"$US"}")
    done <<< "$pairs"
    val="$(secret-tool lookup "${largs[@]}" 2>/dev/null)"
    b64p="$(printf '%s' "$pairs" | base64 -w0)"
    b64v="$(printf '%s' "$val" | base64 -w0)"
    printf '%s\t%s\n' "$b64p" "$b64v" >> "$tmp"
  done
  # Never clobber a good backup with an empty one: if the session collection is
  # momentarily empty (daemon restarting, boot race) but data already exists on
  # disk, keep it instead of overwriting with nothing.
  if [ ! -s "$tmp" ] && [ -s "$BACKUP" ]; then rm -f "$tmp"; return 0; fi
  mv "$tmp" "$BACKUP"
}

restore() {
  local b64p b64v pairs val line
  [ -f "$BACKUP" ] || return 0
  while IFS="$(printf '\t')" read -r b64p b64v; do
    [ -n "$b64p" ] || continue
    pairs="$(printf '%s' "$b64p" | base64 -d 2>/dev/null)"
    val="$(printf '%s' "$b64v" | base64 -d 2>/dev/null)"
    local -a sargs=()
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      sargs+=("${line%%"$US"*}" "${line#*"$US"}")
    done <<< "$pairs"
    [ "${#sargs[@]}" -gt 0 ] || continue
    printf '%s' "$val" | secret-tool store --label='dsh' "${sargs[@]}" >/dev/null 2>&1
  done < "$BACKUP"
}

watch() {
  local interval="${1:-5}"
  while true; do dump; sleep "$interval"; done
}

case "${1:-dump}" in
  dump)    dump ;;
  restore) restore ;;
  watch)   watch "${2:-5}" ;;
  *)       echo "usage: keyring-mirror.sh {dump|restore|watch [interval]}" >&2; exit 2 ;;
esac
