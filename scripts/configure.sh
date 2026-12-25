#!/usr/bin/env bash
# Save your Apple team ID, and optionally a bundle ID prefix, for every game.
# Usage: scripts/configure.sh [<team ID> [<bundle ID prefix>]]
#        scripts/configure.sh --save-sync on|off
# Without arguments, the script lists the teams of your development certificates.
# --save-sync turns iCloud save sync on or off for every game. It needs a paid
# Apple Developer membership.
set -euo pipefail
cd "$(dirname "$0")/.."

if [ $# -eq 0 ]; then
  echo "Teams with an Apple Development certificate on this Mac:"
  dir="$(mktemp -d)"
  security find-certificate -a -c "Apple Development" -p 2>/dev/null |
    awk -v dir="$dir" '/BEGIN CERT/ { n++ } { print > (dir "/" n ".pem") }'
  for cert in "$dir"/*.pem; do
    [ -f "$cert" ] || continue
    openssl x509 -in "$cert" -noout -subject -nameopt multiline |
      awk -F' = ' '/organizationalUnitName/ { team = $2 } /organizationName/ { name = $2 } END { print "  " team "  " name }'
  done | sort -u
  rm -r "$dir"
  echo "If the list is empty, add your Apple ID in Xcode > Settings > Accounts,"
  echo "and then create an Apple Development certificate under Manage Certificates."
  echo "Then run: scripts/configure.sh <team ID>"
  exit 0
fi

if [ "$1" = --save-sync ]; then
  case "${2:-}" in
    on) value=YES ;;
    off) value=NO ;;
    *) echo "Usage: scripts/configure.sh --save-sync on|off" >&2; exit 1 ;;
  esac
  if [ ! -f Signing.local.xcconfig ]; then
    echo "Save your team ID first: scripts/configure.sh <team ID>" >&2
    exit 1
  fi
  other="$(grep -v '^SAVE_SYNC *=' Signing.local.xcconfig || true)"
  printf '%s\nSAVE_SYNC = %s\n' "$other" "$value" > Signing.local.xcconfig
  echo "Save sync is $2. Build and install each game again."
  exit 0
fi

if ! [[ "$1" =~ ^[A-Z0-9]{10}$ ]]; then
  echo "A team ID has 10 capital letters and digits." >&2
  exit 1
fi
if [ $# -gt 1 ] && ! [[ "$2" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]]; then
  echo "A bundle ID prefix looks like com.example." >&2
  exit 1
fi
sync="$(grep '^SAVE_SYNC *=' Signing.local.xcconfig 2>/dev/null || true)"
{
  echo "DEVELOPMENT_TEAM = $1"
  if [ $# -gt 1 ]; then echo "BUNDLE_ID_PREFIX = $2"; fi
  if [ -n "$sync" ]; then echo "$sync"; fi
} > Signing.local.xcconfig
echo "Saved Signing.local.xcconfig. Git ignores this file."
