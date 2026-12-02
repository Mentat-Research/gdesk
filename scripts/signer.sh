# Sourced by build-app.sh. Says whose name a signature would carry before
# anything is signed, and whose name it does carry afterwards.
#
# A Developer ID certificate has its holder's name in it, and that name goes
# into every copy signed with it, for anyone to read (`codesign -dvv`). One
# issued to a person carries that person's name. Copies of this app are
# signed under the company's name or not at all, so the name is written
# here, not taken from the environment: changing it means changing this file.
# If you build your own copies to give out, put your own name here.
SIGN_OWNER="Mentat Research LLC"

# True when a certificate's name is the company's Developer ID: the kind, the
# owner exactly, and a team id in brackets.
is_owner_name() {
  local re='^Developer ID Application: (.*) \(([A-Z0-9]{10})\)$'
  [[ "$1" =~ $re ]] && [ "${BASH_REMATCH[1]}" = "$SIGN_OWNER" ]
}

# identities_meant <listing> <identity>
# The names of the certificates, in a `security find-identity` listing, that
# <identity> could mean to codesign: the one with that hash, or any whose
# name contains it.
identities_meant() {
  local listing="$1" wanted="$2" line hash name
  local re='^[[:space:]]*[0-9]+\) ([0-9A-Fa-f]{40}) "(.*)"'
  local upper
  upper=$(printf '%s' "$wanted" | tr 'a-f' 'A-F')
  while IFS= read -r line; do
    [[ "$line" =~ $re ]] || continue
    hash=$(printf '%s' "${BASH_REMATCH[1]}" | tr 'a-f' 'A-F')
    name="${BASH_REMATCH[2]}"
    if [ "$hash" = "$upper" ] || [[ "$name" == *"$wanted"* ]]; then
      printf '%s\n' "$name"
    fi
  done <<< "$listing"
}

# check_identity <listing> <identity>
# Succeeds only when <identity> means at least one certificate and every one
# it could mean is the company's Developer ID. One that could also mean
# somebody else's is refused: which of them codesign would take is not
# something to leave to chance. Says why on stderr; a name that is not the
# company's is not printed beyond its kind.
check_identity() {
  local listing="$1" wanted="$2" name found=0 bad=""
  while IFS= read -r name; do
    [ -z "$name" ] && continue
    found=$((found + 1))
    is_owner_name "$name" || bad="${name%%:*}"
  done < <(identities_meant "$listing" "$wanted")
  if [ "$found" -eq 0 ]; then
    echo "refusing to sign: no signing certificate on this Mac matches GDESK_SIGN_IDENTITY" >&2
    return 1
  fi
  if [ -n "$bad" ]; then
    echo "refusing to sign: GDESK_SIGN_IDENTITY could mean a certificate (\"$bad: …\") that is not \"Developer ID Application: $SIGN_OWNER (TEAMID)\"." >&2
    echo "Copies of this app are signed under the company's name only. Name that certificate in full, or by its hash." >&2
    return 1
  fi
  return 0
}

# check_authority <what `codesign -d --verbose=2` printed>
# Succeeds only when the app was signed by the company's Developer ID.
check_authority() {
  local first
  first=$(printf '%s\n' "$1" | sed -n '/^Authority=/{s///p;q;}')
  if is_owner_name "$first"; then return 0; fi
  echo "the app is not signed by \"Developer ID Application: $SIGN_OWNER (TEAMID)\"; it is not kept" >&2
  return 1
}
