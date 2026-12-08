#!/usr/bin/env bats
#
# `netdiag --share` — one run as pasteable plain text.
#
# The reason this exists rather than reusing --redact: lib/output.sh
# deliberately stores every run unredacted (it saves REDACT, forces 0,
# restores), and helpers/history.py drops --redact runs from the store
# entirely. So there is no redacted stored copy to read, and redaction of
# a stored run has to happen at read time.

setup() {
  REPO="${BATS_TEST_DIRNAME}/.."
  RUN="$BATS_TEST_TMPDIR/run.json"
  cat > "$RUN" <<'JSON'
{
  "timestamp": "2026-08-25T12:00:00Z",
  "run_id": "2026-08-25-120000",
  "version": "0.10.0",
  "network": {"id": "wifi:ssid=MyHouse,mac=aa:bb:cc:dd:ee:ff", "label": "MyHouse"},
  "interface": {"name": "en0", "type": "Wi-Fi", "ip": "192.168.15.42",
                "gateway": "192.168.15.1", "gateway_mac": "aa:bb:cc:dd:ee:ff"},
  "public": {"ip": "203.0.113.77", "isp": "Example Telecom SA",
             "asn": "AS64496", "city": "Recife", "country": "Brazil",
             "country_iso": "BR"},
  "wifi": {"ssid": "MyHouse", "bssid": "aa:bb:cc:dd:ee:f0", "channel": 52,
           "rssi": -55},
  "ipv6": {"available": true, "global_addr": "2001:db8:1234:5678::1",
           "gateway": "fe80::a8bb:ccff:fedd:eeff"},
  "gateway": {"ip": "192.168.15.1", "loss_pct": 0.0, "rtt_avg_ms": 7.6},
  "internet_latency": {"rtt_avg_ms": 55.0, "loss_pct": 0.0},
  "mtu": {"effective": 1500},
  "ntp": {"drift_seconds": 0.12},
  "dns": [{"resolver": "192.168.15.1", "ok": true},
          {"resolver": "1.1.1.1", "ok": true}],
  "diagnosis": [
    {"severity": "warn", "rule": "WS-1",
     "summary": "Your WiFi channel is crowded on MyHouse at 203.0.113.77."}
  ]
}
JSON
}

share() { python3 "$REPO/helpers/share.py" < "$RUN"; }

@test "no identifying value survives into the shared text" {
  run share
  [ "$status" -eq 0 ]
  for secret in "203.0.113.77" "MyHouse" "aa:bb:cc:dd:ee:ff" \
                "aa:bb:cc:dd:ee:f0" "2001:db8:1234:5678::1" \
                "fe80::a8bb:ccff:fedd:eeff" "192.168.15.42" "Recife"; do
    [[ "$output" != *"$secret"* ]] || {
      echo "leaked: $secret"; echo "$output"; return 1
    }
  done
}

@test "identifying values are masked inside prose, not just in their own fields" {
  # Diagnosis summaries interpolate these values into sentences, so
  # nulling the field alone would leave the same string in the text
  # beside it. This is why the scrub is a substring pass over the whole
  # tree rather than a field-by-field blank.
  run share
  [ "$status" -eq 0 ]
  [[ "$output" == *"[redacted]"* ]] || { echo "$output"; return 1; }
}

@test "the ISP and the RFC1918 gateway are deliberately kept" {
  # ISP and ASN name a provider, which is what makes the report worth
  # reading. A 192.168.x.y identifies nobody and blanking it would gut
  # the router rows.
  run share
  [ "$status" -eq 0 ]
  [[ "$output" == *"Example Telecom SA"* ]] || { echo "ISP was masked"; echo "$output"; return 1; }
  [[ "$output" == *"192.168.15.1"* ]] || { echo "gateway was masked"; echo "$output"; return 1; }
}

@test "the country is kept — two letters are too short to scrub safely" {
  run share
  [ "$status" -eq 0 ]
  [[ "$output" == *"Brazil"* ]] || { echo "$output"; return 1; }
}

@test "the shared report is plain text with no ANSI escapes" {
  run share
  [ "$status" -eq 0 ]
  printf '%s' "$output" | grep -q $'\033' && {
    echo "ANSI escape in shared output"; return 1
  }
  [[ "$output" != "{"* ]] || { echo "still emitting JSON"; return 1; }
}

@test "the shared report carries the report card and the diagnoses" {
  run share
  [ "$status" -eq 0 ]
  [[ "$output" == *"Report"* ]] || { echo "no report card"; echo "$output"; return 1; }
  [[ "$output" == *"What we found"* ]] || { echo "no diagnoses"; echo "$output"; return 1; }
  [[ "$output" == *"crowded"* ]] || { echo "diagnosis prose missing"; echo "$output"; return 1; }
}

@test "the shared report states the measurements a reader needs" {
  run share
  [ "$status" -eq 0 ]
  [[ "$output" == *"7.6"* ]]  || { echo "gateway RTT missing"; return 1; }
  [[ "$output" == *"55"* ]]   || { echo "internet RTT missing"; return 1; }
  [[ "$output" == *"1500"* ]] || { echo "MTU missing"; return 1; }
}

@test "an unmeasured value says so rather than reporting zero" {
  # The CLI's schema draws this line deliberately: treating an unmeasured
  # value as zero is what produced false diagnoses in earlier versions.
  printf '{"timestamp":"2026-08-25T12:00:00Z","gateway":{},"diagnosis":[]}\n' > "$RUN"
  run share
  [ "$status" -eq 0 ]
  [[ "$output" == *"not measured"* ]] || { echo "$output"; return 1; }
  [[ "$output" != *"0.0 ms"* ]] || { echo "reported an unmeasured value as zero"; return 1; }
}

@test "a run with no diagnoses says the network looked healthy" {
  printf '{"timestamp":"2026-08-25T12:00:00Z","gateway":{"rtt_avg_ms":5.0},"diagnosis":[]}\n' > "$RUN"
  run share
  [ "$status" -eq 0 ]
  [[ "$output" == *"Nothing obviously wrong"* ]] || { echo "$output"; return 1; }
}

@test "malformed input fails with a usage error, never a traceback" {
  run bash -c "printf 'not json' | python3 '$REPO/helpers/share.py'"
  [ "$status" -ne 0 ]
  [[ "$output" != *"Traceback"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"not valid JSON"* ]] || { echo "$output"; return 1; }
}

@test "the expert sections are deliberately absent" {
  # bin/hopwatch:483-488 already forces EXPERT=0 under --redact, because
  # the expert panel is where the identifying values live and a
  # partially redacted transcript is worse than none — it looks safe.
  run share
  [ "$status" -eq 0 ]
  [[ "$output" != *"traceroute"* ]] || { echo "expert content leaked"; echo "$output"; return 1; }
}

@test "--share reads a run on stdin with '-'" {
  run bash -c "'$REPO/bin/hopwatch' --share=- < '$RUN'"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Report"* ]] || { echo "$output"; return 1; }
  [[ "$output" != *"203.0.113.77"* ]] || { echo "leaked the public IP"; return 1; }
}

@test "--share on an empty store fails as a usage error, not a diagnosis" {
  # Exit 2 is reserved for a real diagnosis so wrappers can tell the two
  # apart. 'you have no runs' is a 3.
  run env HOME="$BATS_TEST_TMPDIR" "$REPO/bin/hopwatch" --share
  [ "$status" -eq 3 ]
  [[ "$output" == *"no stored run"* ]] || { echo "$output"; return 1; }
}

@test "--share is documented in --help" {
  run "$REPO/bin/hopwatch" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--share"* ]] || return 1
}

@test "--share=- rejects malformed input as a usage error" {
  run bash -c "printf 'not json' | '$REPO/bin/hopwatch' --share=-"
  [ "$status" -ne 0 ]
  [ "$status" -ne 2 ]
  [[ "$output" != *"Traceback"* ]] || { echo "$output"; return 1; }
}

@test "--share with a bogus id exits 3 with a message, not 0 with empty output" {
  run env HOME="$BATS_TEST_TMPDIR" "$REPO/bin/hopwatch" --share=definitely-not-a-real-id
  [ "$status" -eq 3 ]
  [ -n "$output" ] || { echo "empty output on a bogus id"; return 1; }
}

@test "a network name in prose is masked even when wifi.ssid is empty" {
  # Read-time redaction can only mask values the record carries. The name
  # lives in more than one place — network.label and the ssid= component
  # of network.id — and a run whose wifi.ssid came back null can still
  # carry the real name in either, with the CLI having interpolated it
  # into the prose.
  cat > "$RUN" <<'JSON'
{"timestamp":"2026-08-25T12:00:00Z",
 "wifi":{"ssid":null,"bssid":null},
 "network":{"id":"wifi:ssid=SecretHouse,mac=aa:bb:cc:dd:ee:ff","label":"SecretHouse"},
 "diagnosis":[{"severity":"warn","summary":"Channel crowded on SecretHouse."}]}
JSON
  run share
  [ "$status" -eq 0 ]
  [[ "$output" != *"SecretHouse"* ]] || { echo "leaked the network name:"; echo "$output"; return 1; }
}

@test "the hidden-SSID placeholder is not treated as a secret" {
  # netid.sh writes this label when macOS withholds the name. Masking it
  # would turn a generic phrase into a secret and blank it everywhere.
  cat > "$RUN" <<'JSON'
{"timestamp":"2026-08-25T12:00:00Z",
 "network":{"id":"wifi:mac=aa:bb:cc:dd:ee:ff","label":"WiFi (SSID hidden by macOS)"},
 "diagnosis":[]}
JSON
  run share
  [ "$status" -eq 0 ]
  [[ "$output" != *"[redacted] ([redacted]"* ]] || { echo "placeholder was scrubbed:"; echo "$output"; return 1; }
}

@test "a public address the path list never knew about is still masked" {
  # Defence in depth. wan.load_balancing.distinct_ips carries its own copy
  # of the public IP, and traceroute hops carry the ISP's segment. Today
  # those are caught only because public.ip holds an identical string; a
  # record where it does not must not leak.
  cat > "$RUN" <<'JSON'
{"timestamp":"2026-08-25T12:00:00Z",
 "gateway":{"ip":"192.168.1.1","rtt_avg_ms":5.0},
 "diagnosis":[{"severity":"warn","summary":"Upstream hop 203.0.113.99 is slow."}]}
JSON
  run share
  [ "$status" -eq 0 ]
  [[ "$output" != *"203.0.113.99"* ]] || { echo "public address survived:"; echo "$output"; return 1; }
}

@test "the sweep keeps RFC1918 and the probe targets" {
  # An RFC1918 gateway identifies nobody and blanking it would gut the
  # router rows; 1.1.1.1/8.8.8.8 are what netdiag probes, so masking them
  # deletes the reader's only clue about which leg was measured.
  cat > "$RUN" <<'JSON'
{"timestamp":"2026-08-25T12:00:00Z",
 "gateway":{"ip":"192.168.1.1","rtt_avg_ms":5.0},
 "diagnosis":[{"severity":"warn","summary":"Losing 40.0% to 8.8.8.8 but 0.0% to 1.1.1.1; router 10.0.0.1 clean."}]}
JSON
  run share
  [ "$status" -eq 0 ]
  [[ "$output" == *"8.8.8.8"* ]]  || { echo "probe target masked"; echo "$output"; return 1; }
  [[ "$output" == *"1.1.1.1"* ]]  || { echo "probe target masked"; echo "$output"; return 1; }
  [[ "$output" == *"10.0.0.1"* ]] || { echo "RFC1918 masked"; echo "$output"; return 1; }
}

@test "the sweep does not mangle version strings or times" {
  # The IP regex is deliberately loose; ipaddress.ip_address is what
  # decides. A version like 0.10.0 or a time must survive untouched.
  cat > "$RUN" <<'JSON'
{"timestamp":"2026-08-25T12:00:00Z","version":"0.10.0",
 "ntp":{"drift_seconds":0.12},
 "gateway":{"rtt_avg_ms":26.417},
 "diagnosis":[]}
JSON
  run share
  [ "$status" -eq 0 ]
  # The renderer does not print the version, so assert on the numbers it
  # does print: a dotted measurement is exactly the shape the loose IPv4
  # pattern could swallow.
  [[ "$output" == *"26.417"* ]] || { echo "a measurement was mangled"; echo "$output"; return 1; }
  [[ "$output" == *"0.12"* ]]   || { echo "the clock drift was mangled"; echo "$output"; return 1; }
}

@test "--share --json outputs parseable redacted JSON" {
  run python3 "$REPO/helpers/share.py" --json < "$RUN"
  [ "$status" -eq 0 ]
  echo "$output" | python3 -c 'import json, sys; doc = json.load(sys.stdin); assert doc["public"]["ip"] == "[redacted]"'
  for secret in "203.0.113.77" "MyHouse" "aa:bb:cc:dd:ee:ff" \
                "aa:bb:cc:dd:ee:f0" "2001:db8:1234:5678::1" \
                "fe80::a8bb:ccff:fedd:eeff" "192.168.15.42" "Recife"; do
    [[ "$output" != *"$secret"* ]] || {
      echo "leaked in json: $secret"; echo "$output"; return 1
    }
  done
}

# ── --json mirrors emit_json's --redact drops ────────────────────────────

@test "share --json drops the raw-text fields emit_json drops under --redact" {
  # The app shares through this path, so a field emit_json refuses to
  # publish must not leak here just because the record was stored whole.
  cat > "$RUN" <<'JSON'
{"timestamp":"2026-08-25T12:00:00Z",
 "wifi_disconnects":{"count":2,"events":["x disassociated from 11:22:33:44:55:66 NeighbourNet"]},
 "watcher":{"state":"blocked","program":"/Users/someone/Documents/netdiag/bin/hopwatch"},
 "hosts_file":{"custom_count":1,"suspicious_redirects":["10.9.8.7 secret-host.internal"]},
 "diagnosis":[{"severity":"warn","rule":"ND-1",
   "summary":"it runs from /Users/someone/Documents/netdiag/bin/hopwatch, and macOS refuses"}]}
JSON
  run python3 "$REPO/helpers/share.py" --json < "$RUN"
  [ "$status" -eq 0 ]
  for leak in "11:22:33:44:55:66" "NeighbourNet" "someone" "secret-host"; do
    [[ "$output" != *"$leak"* ]] || { echo "leaked: $leak"; echo "$output"; return 1; }
  done
  printf '%s' "$output" | python3 -c "
import json, sys
d = json.load(sys.stdin)
assert d['wifi_disconnects']['events'] == [], d
assert d['wifi_disconnects']['count'] == 2, d      # the count is not identifying
assert d['watcher']['program'] is None, d
assert d['watcher']['state'] == 'blocked', d
assert d['hosts_file']['suspicious_redirects'] == [], d
assert d['hosts_file']['custom_count'] == 1, d
"
}

@test "share sweeps MAC addresses it could not have known about" {
  # A neighbour's BSSID sits in free text no field-sourced secret matches.
  cat > "$RUN" <<'JSON'
{"timestamp":"2026-08-25T12:00:00Z",
 "diagnosis":[{"severity":"warn","summary":"Roamed to 0:1a:2b:3c:4d:5e and AA-BB-CC-DD-EE-FF today."}]}
JSON
  run python3 "$REPO/helpers/share.py" --json < "$RUN"
  [ "$status" -eq 0 ]
  [[ "$output" != *"3c:4d:5e"* && "$output" != *"AA-BB-CC"* ]] || { echo "$output"; return 1; }
  run python3 "$REPO/helpers/share.py" < "$RUN"
  [ "$status" -eq 0 ]
  [[ "$output" != *"3c:4d:5e"* && "$output" != *"AA-BB-CC"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"2026-08-25T12:00:00Z"* ]] || { echo "timestamp was mangled"; echo "$output"; return 1; }
}

@test "share sweeps IPv6 prefixes and addresses that end in '::'" {
  # A `\b`-anchored IPv6 pattern has no boundary after a trailing "::", so
  # it matched a shorter invalid fragment and left the real prefix behind.
  cat > "$RUN" <<'JSON'
{"timestamp":"2026-08-25T12:00:00Z",
 "diagnosis":[{"severity":"info","summary":"Delegated 2804:d4b:a9e0:7f00::/64 and 2804:d4b:a9e0:7f01:: (also 2001:db8:77::5.) via fe80::1 and 2606:4700:4700::1111."}]}
JSON
  for mode in "--json" ""; do
    run python3 "$REPO/helpers/share.py" $mode < "$RUN"
    [ "$status" -eq 0 ]
    for leak in "2804:d4b" "a9e0" "2001:db8:77" "7f01" "2606:4700"; do
      [[ "$output" != *"$leak"* ]] || { echo "leaked $leak ($mode)"; echo "$output"; return 1; }
    done
    # The suffix of the prefix and the kept link-local address survive.
    [[ "$output" == *"[redacted]/64"* ]] || { echo "$output"; return 1; }
    [[ "$output" == *"fe80::1"* ]] || { echo "link-local masked"; echo "$output"; return 1; }
    [[ "$output" == *"2026-08-25T12:00:00Z"* ]] || { echo "timestamp was mangled"; echo "$output"; return 1; }
  done
}

@test "share does not carve a MAC out of a longer IPv6 chain" {
  cat > "$RUN" <<'JSON'
{"timestamp":"2026-08-25T12:00:00Z",
 "diagnosis":[{"severity":"info","summary":"Address 1:2:3:4:5:6:7:8 seen."}]}
JSON
  run python3 "$REPO/helpers/share.py" --json < "$RUN"
  [ "$status" -eq 0 ]
  # Masked whole, not half-masked with ':7:8' left behind.
  [[ "$output" != *":7:8"* ]] || { echo "$output"; return 1; }
}

# ── a user-supplied TARGET names a device on someone's own network ───────

# Add a private-looking TARGET to the fixture run, the way `netdiag TARGET`
# records it: in netdiag_extras, in the DNS rows and in diagnosis prose.
with_target() {
  python3 - "$RUN" "$1" <<'PY'
import json, sys
p, target = sys.argv[1], sys.argv[2]
d = json.load(open(p))
d["netdiag_extras"] = {"target": target,
                       "target_ping": {"loss_pct": 0.0, "rtt_avg_ms": 3.0},
                       "target_traceroute": {"target": target, "hops": []}}
d["dns"].append({"resolver": "192.168.15.1", "name": target, "ok": True})
d["diagnosis"].append({"severity": "info", "rule": "T-1",
                       "summary": f"Could not reach {target} on port 443."})
json.dump(d, open(p, "w"))
PY
}

@test "a .local TARGET is masked in the text, the DNS row and the prose" {
  with_target "nas.smith-family.local"
  run share
  [ "$status" -eq 0 ]
  [[ "$output" != *"smith-family"* ]] || { echo "$output"; return 1; }
  [[ "$output" != *"nas.smith"* ]] || { echo "$output"; return 1; }
}

@test "a .local TARGET is masked in --json too, in every field it appears" {
  with_target "nas.smith-family.local"
  run python3 "$REPO/helpers/share.py" --json < "$RUN"
  [ "$status" -eq 0 ]
  [[ "$output" != *"smith-family"* ]] || { echo "$output"; return 1; }
  printf '%s' "$output" | python3 -c "
import json, sys
d = json.load(sys.stdin)
assert d['netdiag_extras']['target'] == '[redacted]', d['netdiag_extras']
assert d['netdiag_extras']['target_traceroute']['target'] == '[redacted]'
assert d['dns'][-1]['name'] == '[redacted]', d['dns'][-1]
"
}

@test "every private suffix is masked" {
  local host
  for host in printer.lan nas.home router.home.arpa db.internal pc.localdomain wiki.corp intra.intranet; do
    cat > "$RUN" <<'JSON'
{"timestamp":"2026-08-25T12:00:00Z","dns":[],"diagnosis":[]}
JSON
    with_target "$host"
    run share
    [ "$status" -eq 0 ]
    [[ "$output" != *"$host"* ]] || { echo "$host leaked: $output"; return 1; }
  done
}

@test "a single-label TARGET is masked, but only as a whole word" {
  cat > "$RUN" <<'JSON'
{"timestamp":"2026-08-25T12:00:00Z","dns":[],
 "diagnosis":[{"severity":"info","rule":"X","summary":"National Nasdaq feed unreachable."}]}
JSON
  with_target "nas"
  run python3 "$REPO/helpers/share.py" --json < "$RUN"
  [ "$status" -eq 0 ]
  printf '%s' "$output" | python3 -c "
import json, sys
d = json.load(sys.stdin)
assert d['netdiag_extras']['target'] == '[redacted]'
texts = [x['summary'] for x in d['diagnosis']]
assert 'National Nasdaq feed unreachable.' in texts, texts
assert 'Could not reach [redacted] on port 443.' in texts, texts
"
}

@test "a public TARGET is left alone: it identifies nobody" {
  with_target "github.com"
  run share
  [ "$status" -eq 0 ]
  [[ "$output" == *"github.com"* ]] || { echo "$output"; return 1; }
}

@test "a TARGET given as an IP literal follows the address rules, not the hostname rules" {
  with_target "198.51.100.9"
  run share
  [ "$status" -eq 0 ]
  [[ "$output" != *"198.51.100.9"* ]] || { echo "$output"; return 1; }
  with_target "192.168.15.1"
  run python3 "$REPO/helpers/share.py" --json < "$RUN"
  printf '%s' "$output" | python3 -c "
import json, sys
assert json.load(sys.stdin)['netdiag_extras']['target'] == '192.168.15.1'
"
}

@test "share sweeps public IPv6 immediately following a colon-delimited label" {
  cat > "$RUN" <<'JSON'
{"timestamp":"2026-08-25T12:00:00Z",
 "diagnosis":[{"severity":"info","summary":"gateway:2001:db8::1: and host:2606:4700::1"}]}
JSON
  run python3 "$REPO/helpers/share.py" --json < "$RUN"
  [ "$status" -eq 0 ]
  [[ "$output" != *"2001:db8"* ]] || { echo "leaked 2001:db8: $output"; return 1; }
  [[ "$output" != *"2606:4700"* ]] || { echo "leaked 2606:4700: $output"; return 1; }
  [[ "$output" == *"gateway:[redacted]:"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"host:[redacted]"* ]] || { echo "$output"; return 1; }
}

@test "share redacts EUI-64 MAC-derived fe80:: addresses while keeping generic fe80::1" {
  cat > "$RUN" <<'JSON'
{"timestamp":"2026-08-25T12:00:00Z",
 "diagnosis":[{"severity":"info","summary":"Hop fe80::aabb:ccff:fedd:eeff and generic fe80::1"}]}
JSON
  run python3 "$REPO/helpers/share.py" --json < "$RUN"
  [ "$status" -eq 0 ]
  [[ "$output" != *"fedd:eeff"* ]] || { echo "leaked EUI-64 MAC: $output"; return 1; }
  [[ "$output" == *"fe80::1"* ]] || { echo "masked generic fe80::1: $output"; return 1; }
}

@test "share --json nulls run_id and clears wan.load_balancing.distinct_ips" {
  cat > "$RUN" <<'JSON'
{"timestamp":"2026-08-25T12:00:00Z",
 "run_id":"2026-08-25-120000-abc123",
 "wan":{"load_balancing":{"distinct_ips":["198.51.100.10","198.51.100.11"]}},
 "diagnosis":[{"severity":"info","rule":"WAN-1b","summary":"Saw exit IPs 198.51.100.10 and 198.51.100.11"}]}
JSON
  run python3 "$REPO/helpers/share.py" --json < "$RUN"
  [ "$status" -eq 0 ]
  [[ "$output" != *"198.51.100.10"* ]] || { echo "$output"; return 1; }
  [[ "$output" != *"198.51.100.11"* ]] || { echo "$output"; return 1; }
  printf '%s' "$output" | python3 -c "
import json, sys
d = json.load(sys.stdin)
assert d['run_id'] is None, d
assert d['wan']['load_balancing']['distinct_ips'] == [], d
"
}
