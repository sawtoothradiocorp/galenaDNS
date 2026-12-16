#!/usr/bin/env bash
#
# galena-dns — verify a deployed resolver from your own machine.
#
# Tool coverage, and why it takes two of them:
#
#   kdig       DoT, DoH (HTTP/2), DoQ      brew install knot
#   dnslookup  DoH3 (HTTP/3)               brew install ameshkov/tap/dnslookup
#   openssl    post-quantum key exchange   OpenSSL 3.5+ (brew install openssl@3);
#                                          macOS's own /usr/bin/openssl is LibreSSL
#                                          and cannot, so that check SKIPs
#
# kdig cannot do DoH3: its +https is built on libnghttp2, which is HTTP/2 only.
# dig cannot do QUIC at all. So DoH3 needs a third tool, and it is skipped with a
# warning rather than silently passing if dnslookup is not installed.
#
# Certificate verification is real here: kdig uses +tls-ca, which validates the
# chain against the system trust store and fails the handshake on a wrong name.

set -uo pipefail

DOMAIN=""
IP=""
INCLUDE_RATELIMIT=0
RL_QPS=50
RL_BURST=500
TUNNEL_MAX=220
TUNNEL_QTYPES=1
INSECURE=0
DOH_PATH="/dns-query"
MALWARE_CANARY=""
declare -a FEEDS=()

# Fixtures verified live on 2026-09-25. See README for how each was checked.
BLOCKED_AD="scorecardresearch.com"    # present in Hagezi Pro
# The allowlisted domain is read from the zone file rather than hardcoded, so this
# test tracks whatever you actually allow instead of a fixture that may be gone.
ALLOWLIST_FILE=""
DNSSEC_BAD="sigfail.verteiltesysteme.net"
DNSSEC_BAD_ALT="dnssec-failed.org"
DNSSEC_OK="sigok.verteiltesysteme.net"
CONTROL="example.com"

usage() {
  cat <<EOF
Usage: $0 --domain <fqdn> [--ip <addr>] [options]

  --domain FQDN         Public hostname of the resolver (must match its cert)
  --ip ADDR             Connect to this address instead of resolving DOMAIN.
                        Use it to test one specific node behind round-robin.
  --feed URL            Blocklist feed to sample blocked fixtures from.
                        Repeatable. Defaults to Hagezi Pro (ads/trackers).
  --malware-canary DOM  A domain the UPSTREAM resolver should block. Normally
                        discovered automatically by probing a threat feed against
                        the upstream and an unfiltered control; pass this to pin it.
  --allowlist FILE      Allowlist RPZ zone to read a test domain from.
                        Defaults to node/unbound/rpz/allowlist.rpz.
  --include-ratelimit   Also test rate limiting: 90% of the configured burst sent
                        at once must be answered in full, and 120% must be cut
                        off. Run it from an address that is not exempt. If
                        dynamic blocks are on, it can get you blocked briefly.
  --rate QPS/BURST      The configured limit to check against (default 50/500).
                        `make test` passes the deployed values.
  --tunnel MAX/QTYPES   The configured tunnelling limits: longest allowed name in
                        wire bytes (0 = off) and whether NULL/65399 are refused
                        (1/0). Default 220/1; `make test` passes deployed values.
  --insecure            Skip certificate validation (for acme_staging = true).
  -h, --help            This.
EOF
}

while (($#)); do
  case $1 in
    --domain) DOMAIN=$2; shift 2 ;;
    --ip) IP=$2; shift 2 ;;
    --feed) FEEDS+=("$2"); shift 2 ;;
    --malware-canary) MALWARE_CANARY=$2; shift 2 ;;
    --doh-path) DOH_PATH=$2; shift 2 ;;
    --allowlist) ALLOWLIST_FILE=$2; shift 2 ;;
    --include-ratelimit) INCLUDE_RATELIMIT=1; shift ;;
    --rate) RL_QPS=${2%/*}; RL_BURST=${2#*/}; shift 2 ;;
    --tunnel) TUNNEL_MAX=${2%/*}; TUNNEL_QTYPES=${2#*/}; shift 2 ;;
    --insecure) INSECURE=1; shift ;;
    -h | --help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

[[ -n $DOMAIN ]] || {
  echo "--domain is required" >&2
  exit 2
}
# Default tracks what is actually deployed: the ad/tracker feed. `make test`
# overrides this with --feed from the rpz_feed_urls output anyway.
((${#FEEDS[@]})) || FEEDS=("https://cdn.jsdelivr.net/gh/hagezi/dns-blocklists@latest/rpz/pro.txt")
if [[ -z $ALLOWLIST_FILE ]]; then
  ALLOWLIST_FILE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/node/unbound/rpz/allowlist.rpz"
fi

TARGET="${IP:-$DOMAIN}"

if [[ -t 1 ]]; then
  B=$'\e[1m'; G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; D=$'\e[2m'; N=$'\e[0m'
else
  B=''; G=''; Y=''; R=''; D=''; N=''
fi

pass_n=0 fail_n=0 skip_n=0 known_n=0
declare -a FAILED=()

pass() {
  printf '  %sPASS%s %-50s %s\n' "$G" "$N" "$1" "${2:-}"
  ((pass_n++))
}
fail() {
  printf '  %sFAIL%s %-50s %s\n' "$R" "$N" "$1" "${2:-}"
  FAILED+=("$1${2:+ — $2}")
  ((fail_n++))
}
skip() {
  printf '  %sSKIP%s %-50s %s\n' "$Y" "$N" "$1" "${2:-}"
  ((skip_n++))
}
# A limitation that is understood and cannot be fixed from this repository. Not a
# FAIL, because nothing here can make it pass; not a PASS, because it is not one.
known() {
  printf '  %sKNOWN%s %-49s %s\n' "$Y" "$N" "$1" "${2:-}"
  ((known_n++))
}
section() { printf '\n%s%s%s\n' "$B" "$1" "$N"; }

have() { command -v "$1" >/dev/null 2>&1; }

# kdig and dnslookup both print a dig-style header, but kdig separates fields
# with ';' and dnslookup with ',' — so match the token, not the punctuation.
rcode_of() { grep -oE 'status: [A-Z]+' <<< "$1" | head -1 | awk '{print $2}'; }

# kdig's +tls-hostname does not merely set a name — it turns on certificate
# AUTHENTICATION, and it does so even alongside plain +tls. So --insecure has to
# drop it entirely and keep only +tls-sni, which selects the certificate without
# demanding it verify. Getting this wrong made --insecure silently do nothing.
tls_args() {
  if ((INSECURE)); then
    printf '%s\n' "+tls" "+tls-sni=${DOMAIN}"
  else
    printf '%s\n' "+tls-ca" "+tls-hostname=${DOMAIN}" "+tls-sni=${DOMAIN}"
  fi
}

# --- transports ------------------------------------------------------------

q_dot() {
  local ta; IFS=$'\n' read -r -d '' -a ta < <(tls_args; printf '\0')
  kdig "${ta[@]}" +timeout=6 +retry=1 "@${TARGET}" "$1" "${2:-A}" 2>&1
}
q_doh() {
  local ta; IFS=$'\n' read -r -d '' -a ta < <(tls_args; printf '\0')
  kdig "${ta[@]}" "+https=${DOH_PATH}" +timeout=6 +retry=1 "@${TARGET}" "$1" "${2:-A}" 2>&1
}
q_doq() {
  local ta; IFS=$'\n' read -r -d '' -a ta < <(tls_args; printf '\0')
  kdig "${ta[@]}" +quic +timeout=6 +retry=1 "@${TARGET}" "$1" "${2:-A}" 2>&1
}
q_doh3() {
  # dnslookup takes a URL and resolves its host itself, so the hostname URL alone
  # would test whichever node DNS returned — not $TARGET. That was a real bug:
  # `make test` checked DoH3 on a random node per run while reporting it against
  # the one named. A trailing IP pins the connection to the node while the URL's
  # hostname still drives SNI and certificate verification; pinning to a
  # blackhole address was checked to fail, so the pin is real.
  local pin=()
  [[ -n $IP ]] && pin=("$IP")
  if ((INSECURE)); then
    VERIFY=0 dnslookup "$1" "h3://${DOMAIN}${DOH_PATH}" "${pin[@]}" 2>&1
  else
    dnslookup "$1" "h3://${DOMAIN}${DOH_PATH}" "${pin[@]}" 2>&1
  fi
}

# --- post-quantum key exchange -----------------------------------------------
# An OpenSSL that knows X25519MLKEM768 (3.5+). OPENSSL overrides; Homebrew's
# openssl@3 is keg-only, so look where it lives as well as on PATH.
PQ_OPENSSL=""
for c in "${OPENSSL:-}" openssl /opt/homebrew/opt/openssl@3/bin/openssl /usr/local/opt/openssl@3/bin/openssl; do
  [[ -n $c ]] && have "$c" || continue
  if "$c" list -kem-algorithms 2>/dev/null | grep -q X25519MLKEM768; then
    PQ_OPENSSL=$(command -v "$c")
    break
  fi
done
PQ_QUIC=0
[[ -n $PQ_OPENSSL ]] && "$PQ_OPENSSL" s_client -help 2>&1 | grep -qE '^ *-quic\b' && PQ_QUIC=1

# One handshake offering exactly one group. It completes only if the listener
# agrees to that group, so the exit status is the answer and nothing is parsed —
# s_client prints the negotiated group differently over TCP and QUIC. No query
# is sent, and certificates are not this check's business (Transports does that).
handshake() { # group port [quic-alpn]
  local q=() host=$TARGET
  [[ $host == *:* ]] && host="[$host]"
  [[ -n ${3:-} ]] && q=(-quic -alpn "$3")
  timeout 15 "$PQ_OPENSSL" s_client "${q[@]}" -connect "${host}:$2" \
    -servername "$DOMAIN" -groups "$1" </dev/null >/dev/null 2>&1
}
# hybrid | classical | none. A lost packet can fail one handshake, so a hybrid
# failure is only called classical if X25519 then works and hybrid fails AGAIN.
kex_of() { # port [quic-alpn]
  handshake X25519MLKEM768 "$@" && { echo hybrid; return; }
  handshake X25519 "$@" || { echo none; return; }
  handshake X25519MLKEM768 "$@" && echo hybrid || echo classical
}

printf '%sgalena-dns resolver test%s\n' "$B" "$N"
printf '  domain %s   target %s   cert validation %s\n' \
  "$DOMAIN" "$TARGET" "$( ((INSECURE)) && echo OFF || echo ON)"

# ===========================================================================
section "Tooling"
# ===========================================================================
if have kdig; then
  pass "kdig present" "$(kdig --version 2>&1 | head -1)"
else
  fail "kdig present" "brew install knot — DoT, DoH and DoQ cannot be tested without it"
fi
if have dnslookup; then
  pass "dnslookup present" "needed for DoH3"
else
  skip "dnslookup present" "brew install ameshkov/tap/dnslookup — DoH3 will be skipped"
fi
if [[ -n $PQ_OPENSSL ]]; then
  pass "OpenSSL with ML-KEM present" "$("$PQ_OPENSSL" version 2>&1)$( ((PQ_QUIC)) || echo ' — no QUIC client, DoQ/DoH3 key exchange will be skipped')"
else
  skip "OpenSSL with ML-KEM present" "OpenSSL 3.5+ needed (brew install openssl@3) — post-quantum checks will be skipped"
fi

# ===========================================================================
section "Transports"
# ===========================================================================
if have kdig; then
  for spec in "DoT:q_dot" "DoH (HTTP/2):q_doh" "DoQ:q_doq"; do
    label=${spec%%:*}
    fn=${spec##*:}
    out=$($fn "$CONTROL")
    rc=$(rcode_of "$out")
    if [[ $rc == NOERROR ]]; then
      proof=$(grep -oE ';; (HTTP|QUIC) session[^)]*\)' <<< "$out" | head -1)
      [[ -n $proof ]] || proof=$(grep -oE ';; TLS session[^)]*\)' <<< "$out" | head -1)
      pass "${label} resolves ${CONTROL}" "${proof:-NOERROR}"
    else
      fail "${label} resolves ${CONTROL}" "${rc:-no response}: $(grep -iE 'error|warning' <<< "$out" | head -1)"
    fi
  done
else
  skip "DoT / DoH / DoQ" "kdig missing"
fi

if have dnslookup; then
  out=$(q_doh3 "$CONTROL")
  rc=$(rcode_of "$out")
  if [[ $rc == NOERROR ]]; then
    pass "DoH3 (HTTP/3) resolves ${CONTROL}" "via h3://"
  else
    fail "DoH3 (HTTP/3) resolves ${CONTROL}" "${rc:-no response}: $(grep -iE 'error' <<< "$out" | head -1)"
  fi
else
  skip "DoH3 (HTTP/3)" "dnslookup missing (kdig cannot do HTTP/3)"
fi

# ===========================================================================
section "Post-quantum key exchange"
# ===========================================================================
# Recorded DNS-over-TLS traffic is a record of query names, and only the key
# exchange keeps it from being decrypted later by a quantum computer. DoT and DoH
# get the X25519MLKEM768 hybrid from Debian's OpenSSL 3.5 defaults, not from
# anything in dnsdist.conf, so this is the check that notices if that changes.
#
# DoQ and DoH3 are KNOWN, not FAIL: dnsdist terminates QUIC with quiche and its
# own statically linked TLS library, which does not negotiate ML-KEM and which
# dnsdist offers no setting for. Measured 2026-12-07 on both nodes; a control
# against a third-party DoH3 server succeeded with the same client. If an upgrade
# fixes it this reports PASS, and the prober should then require it too
# (PQ_REQUIRED in monitor/galena-probe).
if [[ -z $PQ_OPENSSL ]]; then
  skip "post-quantum key exchange" "no OpenSSL 3.5+ found (set OPENSSL=/path/to/openssl)"
else
  for spec in "DoT:853:" "DoH:443:" "DoQ:853:doq" "DoH3:443:h3"; do
    IFS=: read -r label port alpn <<< "$spec"
    if [[ -n $alpn ]] && ((PQ_QUIC == 0)); then
      skip "${label} key exchange is post-quantum" "this OpenSSL has no QUIC client"
      continue
    fi
    case $(kex_of "$port" ${alpn:+"$alpn"}) in
      hybrid)
        pass "${label} key exchange is post-quantum" "X25519MLKEM768$([[ -n $alpn ]] && echo ' — the QUIC stack gained it; require it in the prober')" ;;
      classical)
        if [[ -n $alpn ]]; then
          known "${label} key exchange is post-quantum" "classical X25519 only — dnsdist's QUIC stack, not this config"
        else
          fail "${label} key exchange is post-quantum" "classical X25519 only — sessions recorded now are decryptable later"
        fi ;;
      none)
        skip "${label} key exchange is post-quantum" "no TLS handshake at all — see Transports above" ;;
    esac
  done
fi

# ===========================================================================
section "DNSSEC validation"
# ===========================================================================
if have kdig; then
  bogus_caught=0
  for bad in "$DNSSEC_BAD" "$DNSSEC_BAD_ALT"; do
    rc=$(rcode_of "$(q_dot "$bad")")
    if [[ $rc == SERVFAIL ]]; then
      pass "bogus signature is rejected" "${bad} -> SERVFAIL"
      bogus_caught=1
    else
      fail "bogus signature is rejected" "${bad} -> ${rc:-no response}, expected SERVFAIL"
    fi
  done
  ((bogus_caught)) || fail "DNSSEC validation is enabled" "no bogus-signature domain was rejected"

  ta_ad=(); IFS=$'\n' read -r -d '' -a ta_ad < <(tls_args; printf '\0')
  out=$(kdig "${ta_ad[@]}" +dnssec +timeout=6 +retry=1 "@${TARGET}" "$DNSSEC_OK" A 2>&1)
  rc=$(rcode_of "$out")
  # The AD bit is the resolver telling us it validated, rather than just not failing.
  if [[ $rc == NOERROR ]] && grep -qE '^;; Flags:.*\bad\b' <<< "$out"; then
    pass "valid signature sets the AD flag" "${DNSSEC_OK}"
  elif [[ $rc == NOERROR ]]; then
    fail "valid signature sets the AD flag" "NOERROR but no AD bit — validation may be off"
  else
    fail "valid signature sets the AD flag" "${DNSSEC_OK} -> ${rc:-no response}"
  fi
else
  skip "DNSSEC checks" "kdig missing"
fi

# ===========================================================================
section "Blocking"
# ===========================================================================
if have kdig; then
  # RPZ `CNAME .` is the NXDOMAIN action.
  rc=$(rcode_of "$(q_dot "$BLOCKED_AD")")
  if [[ $rc == NXDOMAIN ]]; then
    pass "ad/tracker domain is blocked" "${BLOCKED_AD} -> NXDOMAIN"
  else
    fail "ad/tracker domain is blocked" "${BLOCKED_AD} -> ${rc:-no response}, expected NXDOMAIN"
  fi

  # Malware fixtures are sampled from the live feed rather than hardcoded:
  # individual malware domains get delisted within weeks, so a pinned one turns
  # into a scheduled false failure. A 128 KiB range yields a few thousand entries.
  for feed in "${FEEDS[@]}"; do
    feed_name=${feed##*/}
    head_bytes=$(curl -fsSL --max-time 45 -r 0-131072 "$feed" 2>/dev/null || true)
    if [[ -z $head_bytes ]]; then
      skip "sampled domains blocked (${feed_name})" "could not fetch a sample of the feed"
      continue
    fi
    # A response-IP feed triggers on the ANSWER address, not the query name, so
    # there is nothing here a domain lookup could test. `make audit` confirms the
    # zone is loaded; the README shows how to verify one entry by hand.
    if grep -qE '\.rpz-ip[[:space:]]' <<< "$head_bytes"; then
      skip "sampled domains blocked (${feed_name})" "response-IP feed — not testable by domain lookup"
      continue
    fi
    sample=$(grep -oE '^[a-z0-9][a-z0-9.-]+\.[a-z]{2,} CNAME \.$' <<< "$head_bytes" \
      | awk '{print $1}' | sort -u | sort -R | head -3)
    if [[ -z $sample ]]; then
      skip "sampled domains blocked (${feed_name})" "no parsable entries in the sampled range"
      continue
    fi
    n_ok=0 n_tot=0
    while read -r d; do
      [[ -n $d ]] || continue
      n_tot=$((n_tot + 1))
      [[ $(rcode_of "$(q_dot "$d")") == NXDOMAIN ]] && n_ok=$((n_ok + 1))
    done <<< "$sample"
    if ((n_ok == n_tot && n_tot > 0)); then
      pass "sampled domains blocked (${feed_name})" "${n_ok}/${n_tot} -> NXDOMAIN"
    else
      fail "sampled domains blocked (${feed_name})" "only ${n_ok}/${n_tot} returned NXDOMAIN"
    fi
  done

  # The upstream does its own domain-reputation malware blocking, separately from
  # the local feed sampled above — the two were measured to disagree often. There
  # is no list of the upstream's to sample, and a hardcoded fixture would rot for
  # the same reason the local malware fixtures are sampled rather than pinned.
  #
  # So the canary is DISCOVERED: take candidates from a public threat feed, ask the
  # upstream's filtered endpoint and an unfiltered control, and a domain the
  # filtered endpoint denies while the control resolves is one the upstream is
  # actually blocking. Then assert our resolver blocks it too. Self-maintaining,
  # and it tests the upstream that is actually deployed.
  #
  # Note the accepted rcodes. An upstream block is a forged denial, so for a
  # DNSSEC-signed parent zone our LOCAL validator correctly refuses it and the
  # answer is SERVFAIL rather than NXDOMAIN. Both mean blocked. See README.
  # No mapfile or readarray here: macOS ships bash 3.2 and this script is meant to
  # run from a laptop. Same reason the rest of the file avoids GNU-only flags.
  canary=""
  if [[ -n ${MALWARE_CANARY:-} ]]; then
    canary=$MALWARE_CANARY
  elif have dig; then
    cand_src="https://cdn.jsdelivr.net/gh/hagezi/dns-blocklists@latest/rpz/tif.medium.txt"
    probes=0
    while IFS= read -r d; do
      [[ -n $d ]] || continue
      probes=$((probes + 1))
      ((probes <= 25)) || break
      f=$(dig +time=3 +tries=1 @9.9.9.9 "$d" A 2>/dev/null | grep -oE 'status: [A-Z]+' | head -1)
      [[ $f == *NXDOMAIN* ]] || continue
      c=$(dig +time=3 +tries=1 @8.8.8.8 "$d" A 2>/dev/null | grep -oE 'status: [A-Z]+' | head -1)
      [[ $c == *NOERROR* ]] || continue
      canary=$d
      break
    done < <(curl -fsSL --max-time 30 -r 0-262144 "$cand_src" 2>/dev/null \
      | grep -oE '^[a-z0-9][a-z0-9.-]+\.[a-z]{2,} CNAME \.$' | awk '{print $1}' | awk 'NR%7==0')
  fi

  if [[ -z $canary ]]; then
    skip "upstream blocks malware canary" "could not discover one; pass --malware-canary DOMAIN"
  else
    rc=$(rcode_of "$(q_dot "$canary")")
    case $rc in
      NXDOMAIN) pass "upstream blocks malware canary" "${canary} -> NXDOMAIN" ;;
      SERVFAIL) pass "upstream blocks malware canary" "${canary} -> SERVFAIL (signed zone: our validator rejected the forged denial)" ;;
      *)        fail "upstream blocks malware canary" "${canary} -> ${rc:-no response}, expected NXDOMAIN or SERVFAIL" ;;
    esac
  fi

  # Read a testable entry out of the allowlist zone. Wildcards and rpz-ip
  # triggers are skipped deliberately: querying a made-up label under a wildcard
  # usually returns a genuine upstream NXDOMAIN, which looks exactly like the
  # allowlist failing and would be a false alarm.
  if [[ ! -r $ALLOWLIST_FILE ]]; then
    skip "allowlisted domain passes" "no allowlist zone at ${ALLOWLIST_FILE}"
  else
    ALLOWED=$(grep -oE '^[a-z0-9][a-z0-9.-]*[[:space:]]+CNAME[[:space:]]+rpz-passthru\.$' "$ALLOWLIST_FILE" \
      | awk '{print $1}' | grep -v 'rpz-ip$' | head -1)
    if [[ -z $ALLOWED ]]; then
      skip "allowlisted domain passes" "allowlist has no plain-domain entries to test"
      printf '       %sZone order is still checked structurally by `make audit` (section 4).%s\n' "$D" "$N"
    else
      rc=$(rcode_of "$(q_dot "$ALLOWED")")
      if [[ $rc == NOERROR ]]; then
        pass "allowlisted domain passes" "${ALLOWED} -> NOERROR"
        printf '       %sProves passthru precedence only if %s is also on a blocklist.%s\n' "$D" "$ALLOWED" "$N"
      elif [[ $rc == NXDOMAIN ]]; then
        fail "allowlisted domain passes" "${ALLOWED} -> NXDOMAIN; allowlist is not winning (zone order?)"
      else
        fail "allowlisted domain passes" "${ALLOWED} -> ${rc:-no response}"
      fi
    fi
  fi
else
  skip "blocking checks" "kdig missing"
fi

# ===========================================================================
section "Tunnelling limits"
# ===========================================================================
# The boundary is tested exactly — a name of MAX bytes must be answered and one
# of MAX+1 refused — because an off-by-one either way is invisible otherwise.
# Names are random labels under $CONTROL, so each is a cache miss that reaches
# the upstream once: two queries a run, negligible.
#
# Both checks query over DoT with kdig. Without it every rcode comes back empty,
# which read as "returned nothing, expected REFUSED": a FAIL that says the node
# is wrong when only this machine is. Measured 2026-12-09 from an admin host
# without kdig, against nodes whose audit counted the same rules refusing
# traffic. So a missing kdig is a SKIP here, as it is everywhere else.
if ! have kdig; then
  skip "long query names refused" "kdig missing"
elif ((TUNNEL_MAX > 0)); then
  read -r t_at t_over < <(python3 - "$TUNNEL_MAX" "$CONTROL" <<'PY'
import random, string, sys
mx, suffix = int(sys.argv[1]), sys.argv[2]
def mk(L):
    base = suffix.split(".")
    wire = lambda labs: sum(len(l) + 1 for l in labs) + 1
    rem, labs, r = L - wire(base), [], random.SystemRandom()
    while rem > 0:
        n = min(63, rem - 1)
        if rem - (n + 1) == 1:
            n -= 1
        labs.append("".join(r.choice(string.ascii_lowercase + string.digits) for _ in range(n)))
        rem -= n + 1
    assert wire(labs + base) == L
    return ".".join(labs + base)
print(mk(mx), mk(mx + 1))
PY
  )
  r_at=$(rcode_of "$(q_dot "$t_at" A)")
  r_over=$(rcode_of "$(q_dot "$t_over" A)")
  if [[ $r_over == REFUSED && -n $r_at && $r_at != REFUSED ]]; then
    pass "long query names refused" "${TUNNEL_MAX} bytes answered (${r_at}), $((TUNNEL_MAX + 1)) REFUSED"
  elif [[ $r_over != REFUSED ]]; then
    fail "long query names refused" "a $((TUNNEL_MAX + 1))-byte name returned ${r_over:-nothing}, expected REFUSED"
  else
    fail "long query names refused" "a ${TUNNEL_MAX}-byte name returned ${r_at:-nothing} — the limit is tighter than configured"
  fi
else
  skip "long query names refused" "tunnel_max_qname_bytes = 0"
fi
if ! have kdig; then
  skip "tunnel record types refused" "kdig missing"
elif ((TUNNEL_QTYPES)); then
  r_null=$(rcode_of "$(q_dot "$CONTROL" TYPE10)")
  r_priv=$(rcode_of "$(q_dot "$CONTROL" TYPE65399)")
  r_txt=$(rcode_of "$(q_dot "$CONTROL" TXT)")
  if [[ $r_null == REFUSED && $r_priv == REFUSED && -n $r_txt && $r_txt != REFUSED ]]; then
    pass "tunnel record types refused" "NULL and 65399 REFUSED; TXT still answered (${r_txt})"
  else
    fail "tunnel record types refused" "NULL ${r_null:-none}, 65399 ${r_priv:-none}, TXT ${r_txt:-none} — expected REFUSED, REFUSED, answered"
  fi
else
  skip "tunnel record types refused" "refuse_tunnel_qtypes = false"
fi

# ===========================================================================
section "Port 53 closed from outside"
# ===========================================================================
# dig bounds its own timeout, which nc does not do reliably against a filtered
# port — nc -z will sit there forever.
if [[ -n $IP ]]; then
  probe_ip=$IP
else
  probe_ip=$(dig +short "$DOMAIN" A 2>/dev/null | head -1)
fi

# Interception control. Many networks and VPNs transparently redirect ALL
# outbound port-53 traffic to their own resolver, so every address "answers" —
# and this check would FAIL with "open resolver" against a node whose port 53 is
# shut. That happened on 2026-09-27 from a VPN exit, and cost a scare. 192.0.2.1
# is TEST-NET-1 (RFC 5737): nothing serves DNS there, so an answer from it can
# only have come from the network in between.
#
# One attempt is not enough: on 2026-09-27 the same network answered 192.0.2.1
# five times out of five, but a single control query in one run went unanswered,
# and that run FAILed fsn1-a as an open resolver while the monitor host saw its port 53
# closed. So: up to three tries up front, and again the moment a node appears to
# answer — a FAIL needs the node answering AND the dead address staying silent.
network_intercepts() {
  local _
  for _ in 1 2 3; do
    dig @192.0.2.1 +timeout=3 +tries=1 "$CONTROL" A 2>/dev/null | grep -q 'status: NOERROR' && return 0
  done
  return 1
}
intercepted=0
network_intercepts && intercepted=1

if [[ -z $probe_ip ]]; then
  skip "port 53 is closed" "could not determine an address to probe"
elif ((intercepted)); then
  skip "port 53 is closed" "this network intercepts port 53 — 192.0.2.1, which serves no DNS, answered"
  printf '       %sAny port-53 result from here describes your network, not %s.
' "$D" "$probe_ip"
  printf '       Re-run from a network that does not rewrite DNS.%s
' "$N"
else
  closed=1
  for extra in "" "+tcp"; do
    # shellcheck disable=SC2086
    if dig @"$probe_ip" $extra +timeout=3 +tries=1 "$CONTROL" A 2>/dev/null | grep -q 'status: NOERROR'; then
      closed=0
      if network_intercepts; then
        skip "port 53 is closed ($( [[ -z $extra ]] && echo UDP || echo TCP ))" \
          "an answer came back, but 192.0.2.1 answers too — this network intercepts port 53"
      else
        fail "port 53 is closed ($( [[ -z $extra ]] && echo UDP || echo TCP ))" \
          "${probe_ip} answered a plaintext query and this network does not intercept — this is an open resolver"
      fi
    fi
  done
  if ((closed)); then
    # "It timed out" only means something if plain 53 works from here at all.
    # Prove the control path against a resolver known to answer on 53, so the
    # result is a conclusion rather than a hedge.
    if dig @1.1.1.1 +timeout=3 +tries=1 "$CONTROL" A 2>/dev/null | grep -q 'status: NOERROR'; then
      pass "port 53 is closed (UDP and TCP)" "${probe_ip} did not answer; outbound 53 verified working from here"
    else
      pass "port 53 is closed (UDP and TCP)" "${probe_ip} did not answer"
      printf '       %sPASS (weak): outbound 53 does not work from this network either,\n' "$D"
      printf '       so the timeout may be your network rather than the server.\n'
      printf '       Re-run from a network that permits plain DNS.%s\n' "$N"
    fi
  fi
fi

# ===========================================================================
section "Rate limiting"
# ===========================================================================
if ((INCLUDE_RATELIMIT == 0)); then
  skip "rate limiting" "opt in with --include-ratelimit (floods the node from your address)"
elif ! have python3; then
  skip "rate limiting" "python3 missing — the pipelined DoT harness needs it"
else
  # Sequential kdig calls cannot test this: each opens a new TLS connection, which
  # from far away is well under 10 queries a second — below any sane limit — so
  # the old version of this test could never see a drop even from a non-exempt
  # address. This pipelines queries back to back over ONE DoT connection
  # (RFC 7766) and counts answers by DNS ID, which is the only way to put a known
  # number of queries in front of dnsdist within a fraction of a second.
  #
  # Two phases that bracket the token bucket MaxQPSIPRule implements:
  #   1. 90% of the configured burst at once must ALL be answered, on a
  #      connection that stays open;
  #   2. after a pause long enough to refill the bucket, 120% of it must be cut
  #      off.
  # Together they prove the bucket is the configured size, not merely that some
  # limit exists. At the household default (burst 500) that is 450 and 600 —
  # and 450 at once is well past a 50-device household's real peak.
  #
  # Why the count in phase 2 is not checked: on DoT, dnsdist answers a dropped
  # query by CLOSING THE CONNECTION, and answers already in flight die with it.
  # dnsdist evaluates a pipelined batch within milliseconds, so it reaches the
  # first drop — query burst+1 — before most earlier answers are written.
  # Measured 2026-09-27 at burst 500: 450 at once came back 450/450 and open;
  # 600 came back 17 and reset; 900 from an exempt address came back 900/900.
  # 900 stays under setMaxTCPQueriesPerConnection(1000), so every missing answer
  # is a rate-limit drop and not dnsdist closing the connection. Every query is
  # for $CONTROL, served from the packet cache: no load reaches the upstream.
  # Long enough for an emptied bucket to refill completely, plus margin.
  RL_PAUSE=$(( RL_BURST / RL_QPS + 2 ))
  RL_UNDER=$(( RL_BURST * 9 / 10 ))
  RL_OVER=$(( RL_BURST * 12 / 10 ))
  # One connection carries at most setMaxTCPQueriesPerConnection(1000).
  ((RL_OVER > 990)) && RL_OVER=990
  printf '       %s%s queries at once (90%% of the burst), then %s after a %ss refill pause;\n' "$D" "$RL_UNDER" "$RL_OVER" "$RL_PAUSE"
  printf '       an address in rate_limit_exempt_cidrs (default: admin_cidr) sees no drops.%s\n' "$N"
  read -r h_sent h_ans f_sent f_ans elapsed h_closed f_closed < <(python3 - "$TARGET" "$DOMAIN" "$CONTROL" "$INSECURE" "$RL_PAUSE" "$RL_UNDER" "$RL_OVER" <<'PY'
import select, socket, ssl, struct, sys, time
target, domain, name, insecure, pause = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4] == "1", int(sys.argv[5])
under, over = int(sys.argv[6]), int(sys.argv[7])

def conn():
    ctx = ssl.create_default_context()
    if insecure:
        ctx.check_hostname, ctx.verify_mode = False, ssl.CERT_NONE
    return ctx.wrap_socket(socket.create_connection((target, 853), timeout=10), server_hostname=domain)

def query(qid):
    q = struct.pack(">HHHHHH", qid, 0x0100, 1, 0, 0, 0)
    q += b"".join(bytes([len(l)]) + l.encode() for l in name.split(".")) + b"\0" + struct.pack(">HH", 1, 1)
    return struct.pack(">H", len(q)) + q

def phase(n, wait=4.0):
    # dnsdist answers a DROP on DoT by closing the connection, so a reset is an
    # expected outcome here, not an error: count what arrived before it.
    s = conn()
    closed = 0
    try:
        s.sendall(b"".join(query(i) for i in range(n)))
    except OSError:
        closed = 1
    t0, buf, seen, last = time.time(), b"", set(), time.time()
    s.setblocking(False)
    while not closed and time.time() - last < wait and len(seen) < n:
        if select.select([s], [], [], 0.25)[0] or s.pending():
            try:
                chunk = s.recv(65536)
            except ssl.SSLWantReadError:
                continue
            except OSError:
                closed = 1
                break
            if not chunk:
                closed = 1
                break
            buf += chunk
            while len(buf) >= 2 and len(buf) >= 2 + struct.unpack(">H", buf[:2])[0]:
                ln = struct.unpack(">H", buf[:2])[0]
                seen.add(struct.unpack(">H", buf[2:4])[0])
                buf, last = buf[2 + ln:], time.time()
    s.close()
    return len(seen), last - t0, closed

h_ans, _, h_closed = phase(under)
time.sleep(pause)
f_ans, el, f_closed = phase(over)
print(under, h_ans, over, f_ans, f"{el:.1f}", h_closed, f_closed)
PY
  )
  if [[ -z ${h_sent:-} ]]; then
    fail "rate limiting" "the test harness could not connect over DoT"
  else
    expect_max=$(( RL_BURST + RL_QPS * ${elapsed%.*} + RL_QPS + 50 ))
    if ((h_ans == h_sent && h_closed == 0)); then
      pass "burst allowance holds" "${h_ans}/${h_sent} at once, connection kept (burst ${RL_BURST})"
    else
      fail "burst allowance holds" "only ${h_ans}/${h_sent}$( ((h_closed)) && echo ', then dnsdist closed the connection') — the effective burst is below the configured ${RL_BURST}"
    fi
    if ((f_ans == f_sent && f_closed == 0)); then
      fail "limit engages above the burst" "all ${f_sent} answered — is this address exempt, or the burst above ${RL_BURST}?"
    elif ((f_ans > expect_max)); then
      fail "limit engages above the burst" "${f_ans}/${f_sent} answered in ${elapsed}s — more than burst ${RL_BURST} + ${RL_QPS}/s allows"
    else
      pass "limit engages above the burst" "${f_sent} at once cut off$( ((f_closed)) && echo ' — DoT connection closed, as dnsdist does on a drop')"
    fi
  fi
fi

# ===========================================================================
printf '\n%sSummary%s  %sPASS %d%s  %sFAIL %d%s  %sSKIP %d%s  %sKNOWN %d%s\n' \
  "$B" "$N" "$G" "$pass_n" "$N" "$R" "$fail_n" "$N" "$Y" "$skip_n" "$N" "$Y" "$known_n" "$N"

if ((fail_n)); then
  printf '\n%sFailures:%s\n' "$R" "$N"
  printf '  - %s\n' "${FAILED[@]}"
  exit 1
fi
printf '\nResolver looks healthy.\n'
