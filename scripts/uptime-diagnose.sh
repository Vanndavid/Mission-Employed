#!/usr/bin/env bash
# Says where the path to the live site breaks, as seen from wherever this runs.
# .github/workflows/uptime.yml runs it when a check fails, and puts the output
# in the outage issue; Actions -> Uptime -> Run workflow -> "diagnose" runs it
# with the site up, for a baseline. Safe to run by hand from anywhere.
#
#   SITE=https://… scripts/uptime-diagnose.sh
#
# How to read it, top to bottom:
#   Runner   - if these fail too, the runner itself had no internet: not us.
#   DNS      - the address the name resolves to; compare with the server's.
#   Connect  - 22 is sshd on the host, 80/443 are Traefik. 22 connecting while
#              443 does not points at Docker or Traefik on the box; nothing
#              connecting means the box is off or the network in between
#              dropped the runner.
#   Request  - which phase of one HTTPS request stalls.
#   Path     - the route, hop by hop, to port 443. Where the hops stop is
#              where the packets were lost.
# Every line is indented, so none starts with FAIL: uptime.yml reads FAIL
# lines to decide whether an outage changed.
set -uo pipefail

SITE=${SITE:-https://mission-employed.vanndavidteng.com}
HOST=${SITE#https://}
HOST=${HOST%%/*}

section() { printf '\n%s\n' "$1"; }
now_ms() { echo $(( $(date +%s%N) / 1000000 )); }

printf '  from %s at %s\n' "$(hostname)" "$(date -u '+%Y-%m-%d %H:%M:%S UTC')"

section 'Runner: can it reach anything else?'
for url in https://github.com https://www.cloudflare.com/cdn-cgi/trace; do
  out=$(curl -sS -o /dev/null --max-time 10 -w '%{http_code} in %{time_total}s' "$url" 2>&1)
  printf '  %-42s %s\n' "$url" "$out"
done
trace=$(curl -s --max-time 10 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null)
printf '  runner egress %s, Cloudflare colo %s\n' \
  "$(sed -n 's/^ip=//p' <<<"$trace")" "$(sed -n 's/^colo=//p' <<<"$trace")"

section "DNS: what $HOST resolves to"
ip=$(getent ahostsv4 "$HOST" 2>/dev/null | awk 'NR==1 {print $1}')
printf '  %-14s %s\n' 'system' "${ip:-no answer}"
if command -v dig >/dev/null; then
  for ns in 1.1.1.1 8.8.8.8; do
    printf '  %-14s %s\n' "$ns" "$(dig +short +time=3 +tries=1 A "$HOST" @"$ns" 2>&1 | paste -sd' ' -)"
  done
fi
if [[ -z $ip ]]; then
  section 'Stopping: the name does not resolve, so there is nothing to connect to.'
  exit 0
fi

section "Connect: TCP to $ip"
for port in 22 80 443; do
  start=$(now_ms)
  if timeout 10 bash -c ">/dev/tcp/$ip/$port" 2>/dev/null; then
    printf '  %-4s connected in %sms\n' "$port" $(( $(now_ms) - start ))
  else
    printf '  %-4s no connection within 10s\n' "$port"
  fi
done

section 'Request: one HTTPS request to /api/health, by phase'
out=$(curl -sS -o /dev/null --max-time 20 --resolve "$HOST:443:$ip" \
  -w 'connect %{time_connect}s, tls %{time_appconnect}s, first byte %{time_starttransfer}s, total %{time_total}s, HTTP %{http_code}' \
  "https://$HOST/api/health" 2>&1)
sed 's/^/  /' <<<"$out"

section "Path: route to $ip port 443"
mtr=$(command -v mtr)
# Installs mtr only on a GitHub runner, which is thrown away after the job.
# Run by hand, it uses mtr if it is there and never installs anything.
if [[ -z $mtr && ${GITHUB_ACTIONS:-} == true ]]; then
  timeout 90 sudo apt-get install -y -qq --no-install-recommends mtr-tiny >/dev/null 2>&1 \
    || { timeout 60 sudo apt-get update -qq >/dev/null 2>&1 \
         && timeout 90 sudo apt-get install -y -qq --no-install-recommends mtr-tiny >/dev/null 2>&1; }
  mtr=$(command -v mtr)
fi
if [[ -z $mtr ]]; then
  printf '  mtr is not installed here (apt install mtr-tiny for the route)\n'
else
  # TCP SYNs to 443, as the probe sends, so a firewall that drops ICMP or UDP
  # does not hide the route. Raw sockets need root.
  sudo=; [[ $EUID != 0 ]] && sudo='sudo -n'
  timeout 90 $sudo "$mtr" --tcp --port 443 --report --report-wide --show-ips --aslookup \
    --report-cycles 5 "$ip" 2>&1 | sed 's/^/  /'
fi
