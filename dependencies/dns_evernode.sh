#!/bin/sh
# Evernode DNS v.99 - acme.sh DNS-01 hook
# Install as dnsapi/dns_evernode.sh. No per-domain configuration needed.
# Direct DNS first; recursive DNS (EVERNODE_DNS_RESOLVER -> 8.8.8.8 -> 1.1.1.1),
# verified HTTPS DoH (Google -> Cloudflare), and dig +trace zone fallback.

# acme.sh entry points (do not execute anything when this file is sourced).
dns_evernode_add() {
  _evernode_update addtxt "$1" "$2"
}

dns_evernode_rm() {
  _evernode_update rmtxt "$1" "$2"
}

# Build ordered recursive resolver list: EVERNODE_DNS_RESOLVER (if valid) -> 8.8.8.8 -> 1.1.1.1.
_evernode_resolvers() (
  _en_seen=' '
  for _en_r in "${EVERNODE_DNS_RESOLVER:-}" 8.8.8.8 1.1.1.1; do
    _en_r="${_en_r#@}"
    if [ -z "$_en_r" ]; then continue; fi
    if ! printf '%s' "$_en_r" | grep -Eq '^[A-Za-z0-9.:-]+$'; then continue; fi
    if [ "${_en_seen#*" $_en_r "}" != "$_en_seen" ]; then continue; fi
    _en_seen="${_en_seen}${_en_r} "
    printf '%s\n' "$_en_r"
  done
)

# Accept only exact-owner IN records of the requested type, not ancestor NS.
# Output canonical owner for SOA, target for NS. Reject unsuccessful DNS packets.
_evernode_parse_dns() {
  LC_ALL=C awk -v owner="${1%.}." -v kind="$2" '
    /^;; ->>HEADER<<-/ { ok = ($0 ~ /status: NOERROR,/) }
    tolower($1)==tolower(owner) && toupper($3)=="IN" && toupper($4)==kind && NF>=5 {
      if (kind=="SOA") records[tolower($1)]=1
      else records[tolower($5)]=1
    }
    END { if (ok) for (r in records) print r }
  ' | LC_ALL=C sort -u
}

# Only conventional DNS names can become API hostnames. Normalize final dots.
_evernode_valid_ns() {
  LC_ALL=C awk '
    {
      n=tolower($0); sub(/\.$/,"",n)
      if (length(n)>253) next
      c=split(n,a,"."); if(c<2) next
      good=1
      for(i=1;i<=c;i++) if(length(a[i])>63 || a[i]!~/^[a-z0-9]([a-z0-9-]*[a-z0-9])?$/) good=0
      if(good) print n "."
    }
  ' | LC_ALL=C sort -u
}

# Recursive DNS helper. Use only the answer section for recursive lookups.
# Tries EVERNODE_DNS_RESOLVER -> 8.8.8.8 -> 1.1.1.1; stops once a resolver replies cleanly.
_evernode_recursive() (
  _en_q="$1"
  _en_type="$2"
  command -v dig >/dev/null 2>&1 || return 1
  _en_answered=false
  for _en_res in $(_evernode_resolvers); do
    _en_pkt=$(dig "@$_en_res" "$_en_q" "$_en_type" +recurse +noall +comments +answer +time=2 +tries=1 2>/dev/null) || :
    _en_out=$(printf '%s\n' "$_en_pkt" | _evernode_parse_dns "$_en_q" "$_en_type")
    if [ -n "$_en_out" ]; then
      printf '%s\n' "$_en_out"
      return 0
    fi
    if [ "${_en_pkt#*"status: NOERROR,"}" != "$_en_pkt" ] || [ "${_en_pkt#*"status: NXDOMAIN,"}" != "$_en_pkt" ]; then
      _en_answered=true
      break
    fi
  done
  [ "$_en_answered" = true ] && return 0
  return 1
)

# Parse DoH JSON using jq (already installed on all Evernode/Sashimono hosts).
# If jq is unavailable on a non-Sashimono host, normal DNS and dig +trace remain active.
_evernode_parse_doh() (
  _en_owner="${1%.}."
  _en_kind="$2"
  if [ "$_en_kind" = "NS" ]; then
    _en_num=2
  elif [ "$_en_kind" = "SOA" ]; then
    _en_num=6
  else
    return 1
  fi
  command -v jq >/dev/null 2>&1 || return 1
  jq -r --arg owner "$_en_owner" --argjson kind "$_en_num" '
    select(.Status == 0 and .TC == false) | .Answer[]? |
    select(.type == $kind and (.name | ascii_downcase | rtrimstr(".")) == ($owner | ascii_downcase | rtrimstr("."))) |
    if $kind == 6 then .name else .data end | select(type == "string")
  ' 2>/dev/null
)

# Pin only the HTTPS bootstrap address, keeping normal certificate validation.
# Google is preferred; Cloudflare is an independent fallback.
_evernode_doh() (
  _en_q="$1"
  _en_kind="$2"
  command -v curl >/dev/null 2>&1 || return 1
  command -v jq >/dev/null 2>&1 || return 1
  for _en_provider in google cloudflare; do
    if [ "$_en_provider" = "google" ]; then
      _en_url='https://dns.google/resolve'
      _en_pin='dns.google:443:8.8.8.8'
    else
      _en_url='https://cloudflare-dns.com/dns-query'
      _en_pin='cloudflare-dns.com:443:1.1.1.1'
    fi
    _en_result=$(curl -fsS --connect-timeout 3 --max-time 5 --resolve "$_en_pin" \
      -H 'accept: application/dns-json' --get --data-urlencode "name=$_en_q" \
      --data-urlencode "type=$_en_kind" "$_en_url" 2>/dev/null |
      _evernode_parse_doh "$_en_q" "$_en_kind") || :
    if [ -n "$_en_result" ]; then
      printf '%s\n' "$_en_result" | LC_ALL=C sort -u
      return 0
    fi
  done
  return 1
)

# Fallback authoritative zone discovery via dig +trace (mirrors domain_ssl_update.sh).
_evernode_trace_zone() (
  _en_target="${1%.}"
  command -v dig >/dev/null 2>&1 || return 1
  for _en_res in $(_evernode_resolvers); do
    _en_traced=$(dig +trace +time=2 +tries=1 "$_en_target" "@$_en_res" 2>/dev/null |
      LC_ALL=C awk '
        !/^;/ && toupper($3)=="IN" && toupper($4)=="NS" && $1!="." { z=tolower($1) }
        END { if (z!="") print z }
      ' | _evernode_valid_ns)
    if [ -n "$_en_traced" ]; then
      printf '%s\n' "$_en_traced"
      return 0
    fi
  done
  return 1
)

# Find the closest enclosing authoritative zone, including subdomain zones.
# Uses label-walking SOA (recursive DNS -> DoH), falling back to dig +trace if SOA lookup fails.
_evernode_parent_zone() (
  _en_orig="${1%.}"
  _en_candidate="$_en_orig"
  while [ -n "$_en_candidate" ]; do
    _en_soa=$(_evernode_recursive "$_en_candidate" SOA) || _en_soa=""
    if [ -z "$_en_soa" ]; then
      _en_soa=$(_evernode_doh "$_en_candidate" SOA) || _en_soa=""
    fi
    if [ -n "$_en_soa" ]; then
      printf '%s.\n' "$_en_candidate"
      return 0
    fi
    if [ "${_en_candidate#*.}" != "$_en_candidate" ]; then
      _en_candidate="${_en_candidate#*.}"
    else
      break
    fi
  done
  _info "SOA walk did not locate zone for $_en_orig; trying dig +trace fallback..." >&2
  _en_traced=$(_evernode_trace_zone "$_en_orig") || _en_traced=""
  if [ -n "$_en_traced" ]; then
    printf '%s\n' "$_en_traced"
    return 0
  fi
  return 1
)

# Discover challenge NS targets. stdout contains only names; logs go to stderr.
_evernode_challenge_ns() (
  _en_full="$1"
  _en_parent="${_en_full#*.}"
  _en_zone=$(_evernode_parent_zone "$_en_parent") || :
  _en_targets=""
  if [ -n "$_en_zone" ]; then
    _info "Authoritative zone for $_en_full is $_en_zone" >&2
    _en_parents=$(_evernode_recursive "$_en_zone" NS | _evernode_valid_ns)
    if [ -z "$_en_parents" ]; then
      _en_parents=$(_evernode_doh "$_en_zone" NS | _evernode_valid_ns)
    fi
    if [ -n "$_en_parents" ]; then
      _info "nameserver list secured, with $(printf '%s\n' "$_en_parents" | wc -l | tr -d ' ') in list." >&2
      for _en_ns in $_en_parents; do
        _info "Querying $_en_ns for NS records of $_en_full..." >&2
        _en_targets=$(dig @"$_en_ns" "$_en_full" NS +norecurse +noall +comments +answer +authority +time=2 +tries=1 2>/dev/null |
          _evernode_parse_dns "$_en_full" NS | _evernode_valid_ns)
        if [ -n "$_en_targets" ]; then
          printf '%s\n' "$_en_targets"
          return 0
        fi
        _info "Direct lookup failed for $_en_ns" >&2
      done
    fi
  fi
  # A failed parent lookup must not prevent exact challenge discovery.
  _info "Trying recursive DNS for $_en_full..." >&2
  _en_targets=$(_evernode_recursive "$_en_full" NS | _evernode_valid_ns)
  if [ -n "$_en_targets" ]; then
    _info "Recursive DNS discovery succeeded." >&2
    printf '%s\n' "$_en_targets"
    return 0
  fi
  _info "Trying DNS-over-HTTPS for $_en_full..." >&2
  _en_targets=$(_evernode_doh "$_en_full" NS | _evernode_valid_ns)
  if [ -n "$_en_targets" ]; then
    _info "DNS-over-HTTPS discovery succeeded." >&2
    printf '%s\n' "$_en_targets"
    return 0
  fi
  return 1
)

# Shared ADD/REMOVE workflow. Subshell isolates variables from acme.sh internals.
_evernode_update() (
  _en_action="$1"
  _en_full=$(printf '%s' "${2%.}" | LC_ALL=C tr '[:upper:]' '[:lower:]')
  _en_txt="$3"
  if [ "$_en_action" != "addtxt" ] && [ "$_en_action" != "rmtxt" ]; then
    return 1
  fi
  if [ "${_en_full#_acme-challenge.}" = "$_en_full" ]; then
    _err "Invalid ACME challenge name."
    return 1
  fi
  # Valid ACME DNS-01 tokens are base64url strings; this also makes JSON safe.
  if [ -z "$_en_txt" ] || ! printf '%s' "$_en_txt" | grep -Eq '^[A-Za-z0-9_-]+$'; then
    _err "Invalid ACME TXT token."
    return 1
  fi
  _en_parent="${_en_full#*.}"
  if [ "$(printf '%s\n' "$_en_parent" | _evernode_valid_ns)" != "${_en_parent}." ]; then
    _err "Invalid ACME challenge domain."
    return 1
  fi
  _info "### Evernode DNS v.99 script running ($_en_action) for $_en_full"
  _en_records=$(_evernode_challenge_ns "$_en_full") || :
  if [ -z "$_en_records" ]; then
    _err "Unable to discover exact ACME nameservers for $_en_full."
    return 1
  fi
  _en_success=false
  _en_seen=' '
  _en_body=$(printf '{"domain":"%s","txt":"%s"}' "$_en_full" "$_en_txt")
  for _en_record in $_en_records; do
    _info "Processing NS record: $_en_record"
    # Preserve the original Evernode naming convention: nsX.example.com -> dnsapi.example.com (no trailing dot).
    _en_suffix="${_en_record#*.}"
    _en_suffix="${_en_suffix%.}"
    if [ "${_en_suffix#*.}" = "$_en_suffix" ]; then continue; fi
    _en_api="https://dnsapi.${_en_suffix}/${_en_action}"
    if [ "${_en_seen#*" $_en_api "}" != "$_en_seen" ]; then continue; fi
    _en_seen="${_en_seen}${_en_api} "
    _debug "using URL $_en_api for API command"
    if response=$(_post "$_en_body" "$_en_api" "" "POST" "application/json"); then
      # Accept JSON objects (.message/.status/.result containing "successfully" with no .error),
      # JSON strings, or non-JSON plain-text success responses, while rejecting error responses.
      _en_ok=no
      if command -v jq >/dev/null 2>&1; then
        _en_jq=$(printf '%s' "$response" | jq -r 'if type == "object" then (if (.error == null and ((.message // .status // .result // "") | tostring | contains("successfully"))) then "yes" else "no" end) elif type == "string" then (if contains("successfully") then "yes" else "no" end) else "no" end' 2>/dev/null) || _en_jq=""
        if [ "$_en_jq" = yes ] || [ "$_en_jq" = no ]; then
          _en_ok="$_en_jq"
        elif _contains "$response" 'successfully' && ! _contains "$response" '"error"'; then
          _en_ok=yes
        fi
      else
        if _contains "$response" 'successfully' && ! _contains "$response" '"error"'; then _en_ok=yes; fi
      fi
      if [ "$_en_ok" = yes ]; then
        _info "Successfully completed $_en_action for $_en_full using $_en_api"
        _en_success=true
        continue
      fi
    fi
    _debug "API response: $response"
    _err "Failed $_en_action for $_en_full using $_en_api"
  done
  if [ "$_en_success" = true ]; then
    _info "overall success in $_en_action for $_en_full"
    _info "###### script return"
    return 0
  fi
  _err "overall error in $_en_action for $_en_full"
  _info "###### script return"
  return 1
)
