#!/bin/bash
# Tries the rule in signer.sh against made-up certificates: no keychain is
# read and nothing is signed. Exits 1 if any case comes out wrong.
#
#   scripts/test-signer.sh
set -uo pipefail
cd "$(dirname "$0")/.."
source scripts/signer.sh

A=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
B=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB
C=CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC
D=DDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD
E=EEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEE
F=FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF
LISTING="  1) $A \"Apple Development: Sam Sample (ABCDE12345)\"
  2) $B \"Developer ID Application: Sam Sample (ABCDE12345)\"
  3) $C \"Developer ID Application: Mentat Research LLC (ABCDE12345)\"
  4) $D \"Developer ID Application: Mentat Research LLC Holdings (ABCDE12345)\"
  5) $E \"Apple Development: Mentat Research LLC (ABCDE12345)\"
  6) $F \"Developer ID Application: Sam Sample (ABCDE12345)\" (CSSMERR_TP_CERT_REVOKED)
     6 valid identities found"
# A Mac that has the company's certificate and nothing like it.
ALONE="  1) $A \"Apple Development: Sam Sample (ABCDE12345)\"
  2) $C \"Developer ID Application: Mentat Research LLC (ABCDE12345)\"
     2 valid identities found"

FAILED=0
expect() { # expect <ok|refused> <what> <command...>
  local want="$1" what="$2" got; shift 2
  if "$@" 2>/dev/null; then got=ok; else got=refused; fi
  if [ "$got" = "$want" ]; then
    printf 'ok    %-8s %s\n' "$want" "$what"
  else
    printf 'WRONG %-8s %s (was %s)\n' "$want" "$what" "$got"
    FAILED=1
  fi
}

expect ok      "the company's certificate, by its hash"            check_identity "$LISTING" "$C"
expect ok      "the same hash in small letters"                    check_identity "$LISTING" "cccccccccccccccccccccccccccccccccccccccc"
expect ok      "the company's certificate, named in full"          check_identity "$LISTING" "Developer ID Application: Mentat Research LLC (ABCDE12345)"
expect ok      "the company's name alone, where nothing else has it" check_identity "$ALONE" "Mentat Research LLC"
expect refused "a person's Developer ID, by its hash"              check_identity "$LISTING" "$B"
expect refused "a person's Developer ID, by name"                  check_identity "$LISTING" "Developer ID Application: Sam Sample"
expect refused "a person's name alone"                             check_identity "$LISTING" "Sam Sample"
expect refused "a person's revoked Developer ID"                   check_identity "$LISTING" "$F"
expect refused "a development certificate, by its hash"            check_identity "$LISTING" "$A"
expect refused "the company's development certificate"             check_identity "$LISTING" "$E"
expect refused "a company with a longer name"                      check_identity "$LISTING" "$D"
expect refused "a name that two certificates share"                check_identity "$LISTING" "Developer ID Application: Mentat Research LLC"
expect refused "the company's name, shared by other kinds"         check_identity "$LISTING" "Mentat Research LLC"
expect refused "any Developer ID at all"                           check_identity "$LISTING" "Developer ID Application"
expect refused "a certificate that is not there"                   check_identity "$LISTING" "Nobody At All"
expect refused "an empty keychain"                                 check_identity "     0 valid identities found" "$C"

expect ok      "an app signed by the company" check_authority "Executable=/x/GDesk
Identifier=llc.mentatresearch.GDesk
Authority=Developer ID Application: Mentat Research LLC (ABCDE12345)
Authority=Developer ID Certification Authority
Authority=Apple Root CA
TeamIdentifier=ABCDE12345"
expect refused "an app signed by a person" check_authority "Identifier=llc.mentatresearch.GDesk
Authority=Developer ID Application: Sam Sample (ABCDE12345)
Authority=Developer ID Certification Authority
Authority=Apple Root CA"
expect refused "an app signed ad hoc" check_authority "Identifier=llc.mentatresearch.GDesk
Signature=adhoc
TeamIdentifier=not set"
expect refused "an app signed with a development certificate" check_authority "Authority=Apple Development: Mentat Research LLC (ABCDE12345)
Authority=Apple Worldwide Developer Relations Certification Authority
Authority=Apple Root CA"

if [ "$FAILED" = 0 ]; then echo "all as expected"; else echo "SOME CASES CAME OUT WRONG"; fi
exit "$FAILED"
