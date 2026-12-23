#!/usr/bin/env bash
# set-port-ip.sh - set the IPv4 address of ethernet ports with nmcli.
#
#   bash set-port-ip.sh                                   choose a port from a menu
#   bash set-port-ip.sh --profile network.json            set up every port in the file
#   bash set-port-ip.sh --profile network.json --dry-run  check the file, change nothing

set -uo pipefail

die() { echo "Error: $*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage: bash set-port-ip.sh [--profile FILE [--dry-run]]

  (no options)     Choose a port and settings from a menu.
  --profile FILE   Set up every port listed in a JSON file, without prompts.
  --dry-run        With --profile: check the file and show the plan only.
  -h, --help       Show this help.

Profile format:
  {
    "ports": [
      { "name": "Starlink", "port": "enp1s0", "mode": "dhcp" },
      { "name": "Cameras",  "port": "enp3s0", "mode": "static",
        "address": "192.168.76.10/24" }
    ]
  }

  port      Port name (enp1s0) or MAC address. Required.
  mode      "dhcp" or "static". Required.
  address   IP with optional prefix (default /24). Required for static.
  gateway   Optional, static only. Leave out for no gateway.
  dns       Optional, static only. A list: ["1.1.1.1", "8.8.8.8"]
  name      Optional label.
EOF
}

# Prompts exit cleanly on Ctrl+D instead of looping forever.
ask() { read -r -p "$1" "$2" || { echo; die "No input, nothing changed."; }; }

confirm() {
    local reply
    ask "$1 [y/N]: " reply
    [[ $reply =~ ^[Yy]([Ee][Ss])?$ ]]
}

valid_ip() {
    local octet
    [[ $1 =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    for octet in "${BASH_REMATCH[@]:1}"; do
        [[ $octet == 0 || $octet != 0* ]] || return 1
        (( octet <= 255 )) || return 1
    done
}

ip_to_int() {
    local a b c d
    IFS=. read -r a b c d <<< "$1"
    echo $(( (a << 24) | (b << 16) | (c << 8) | d ))
}

mask_of() { echo $(( (0xFFFFFFFF << (32 - $1)) & 0xFFFFFFFF )); }

# same_net IP1 IP2 PREFIX
same_net() {
    local m
    m=$(mask_of "$3")
    (( ($(ip_to_int "$1") & m) == ($(ip_to_int "$2") & m) ))
}

current_ips() { ip -o -4 addr show dev "$1" 2>/dev/null | awk '{print $4}' | paste -sd' ' -; }
mac_of() { cat "/sys/class/net/$1/address" 2>/dev/null; }
has_link() { [[ $(cat "/sys/class/net/$1/carrier" 2>/dev/null) == 1 ]]; }
is_unmanaged() { [[ $(nmcli -g GENERAL.STATE device show "$1") == *unmanaged* ]]; }

unmanaged_help="NetworkManager doesn't manage it, so nmcli can't change it.
On Ubuntu Server, set 'renderer: NetworkManager' in /etc/netplan/*.yaml,
then run: sudo netplan apply"

# warn_overlap DEV ADDR PREFIX [DEVICES TO SKIP...]
warn_overlap() {
    local dev=$1 addr=$2 prefix=$3 other cidr op small
    shift 3
    while read -r other cidr; do
        [[ $other == "$dev" || $other == lo || " $* " == *" $other "* ]] && continue
        op=32
        [[ $cidr == */* ]] && op=${cidr#*/}
        small=$(( op < prefix ? op : prefix ))
        if same_net "$addr" "${cidr%%/*}" "$small"; then
            echo "WARNING: $other already uses $cidr, which overlaps $addr/$prefix on $dev."
            echo "         Traffic may go out the wrong port."
        fi
    done < <(ip -o -4 addr show | awk '{print $2, $4}')
}

# warn_ssh DEV - warn when this port carries the SSH session running the script
warn_ssh() {
    local ssh_ip
    read -r _ _ ssh_ip _ <<< "${SSH_CONNECTION:-}"
    if [[ -n ${ssh_ip:-} && " $(current_ips "$1") " == *" $ssh_ip/"* ]]; then
        echo "WARNING: you are connected over SSH through $1. You may be disconnected."
    fi
}

# restore_port DEV UUID CREATED [OLD SETTINGS...]
restore_port() {
    local dev=$1 uuid=$2 created=$3
    shift 3
    if (( created )); then
        nmcli connection delete "$uuid" >/dev/null
    else
        nmcli connection modify "$uuid" "$@" &&
            nmcli --wait 30 connection up "$uuid" ifname "$dev" >/dev/null
    fi
}

# apply_port DEV MODE ADDR PREFIX GATEWAY DNS
# Returns non-zero if the port could not be set. It is put back first.
apply_port() {
    local dev=$1 mode=$2 addr=$3 prefix=$4 gw=$5 dns=$6
    local reply owner uuid u out prop never created=0
    local old=() new=()

    # Check that no other device already has this address.
    if [[ $mode == static ]] && has_link "$dev" && command -v arping >/dev/null; then
        echo "Checking whether $addr is free..."
        reply=$(LC_ALL=C arping -D -c 3 -w 4 -I "$dev" "$addr" 2>/dev/null | grep -i 'reply from' | head -n 1)
        if [[ -n $reply ]]; then
            owner=$(grep -oiE '([0-9a-f]{2}:){5}[0-9a-f]{2}' <<< "$reply" | head -n 1)
            echo "Error: $addr is already used by another device on $dev (MAC ${owner:-unknown})." >&2
            echo "$dev was not changed. Try a different address." >&2
            return 1
        fi
    fi

    # Find the port's connection profile, or create one.
    uuid=$(nmcli -g GENERAL.CON-UUID device show "$dev" 2>/dev/null)
    [[ $uuid == -- ]] && uuid=""
    if [[ -z $uuid ]]; then
        while read -r u; do
            if [[ $(nmcli -g connection.interface-name connection show "$u") == "$dev" ]]; then
                uuid=$u
                break
            fi
        done < <(nmcli -t -f UUID,TYPE connection show | awk -F: '$2 == "802-3-ethernet" {print $1}')
    fi
    if [[ -z $uuid ]]; then
        out=$(nmcli connection add type ethernet ifname "$dev" con-name "port-$dev" autoconnect no) ||
            { echo "Error: could not create a profile for $dev." >&2; return 1; }
        # nmcli prints the new profile's UUID in its success message.
        uuid=$(grep -oE '[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}' <<< "$out" | tail -n1)
        [[ -n $uuid ]] || { echo "Error: created profile port-$dev but could not read its ID." >&2; return 1; }
        created=1
    fi

    # Save the old settings so they can be restored.
    for prop in connection.interface-name connection.autoconnect ipv4.method ipv4.gateway \
                ipv4.addresses ipv4.dns ipv4.never-default; do
        old+=("$prop" "$(nmcli -e no -g "$prop" connection show "$uuid")")
    done

    new=(connection.interface-name "$dev" connection.autoconnect yes)
    if [[ $mode == static ]]; then
        # With no gateway, never let this port become the internet route.
        never=yes
        [[ -n $gw ]] && never=no
        new+=(ipv4.method manual ipv4.addresses "$addr/$prefix" ipv4.gateway "$gw"
              ipv4.dns "$dns" ipv4.never-default "$never")
    else
        new+=(ipv4.method auto ipv4.gateway "" ipv4.addresses "" ipv4.dns "" ipv4.never-default no)
    fi

    if ! nmcli connection modify "$uuid" "${new[@]}"; then
        (( created )) && restore_port "$dev" "$uuid" 1
        echo "Error: NetworkManager rejected the settings. $dev was not changed." >&2
        return 1
    fi

    if ! has_link "$dev"; then
        echo "Saved. No cable is detected on $dev, so it will take effect when you plug one in."
        return 0
    fi

    echo "Applying..."
    if ! nmcli --wait 30 connection up "$uuid" ifname "$dev" >/dev/null; then
        if [[ $mode == static ]]; then
            echo "Another device may already be using $addr." >&2
        else
            echo "No network answered the DHCP request on $dev." >&2
        fi
        echo "The new settings failed. Restoring the old ones..." >&2
        if restore_port "$dev" "$uuid" "$created" "${old[@]}"; then
            echo "Error: $dev was put back to its previous settings." >&2
        else
            echo "Error: could not fully restore $dev. Check it with: nmcli device show $dev" >&2
        fi
        return 1
    fi
    echo "Done. $dev is now: $(current_ips "$dev")"
}

# read_profile FILE - check the JSON and print one line per port:
# port, mode, address, prefix, gateway, dns, name (separated by \x1f)
read_profile() {
    python3 -I - "$1" <<'PY'
import ipaddress, json, sys

KEYS = {"name", "port", "mode", "address", "gateway", "dns"}
errors = []


def no_duplicates(pairs):
    out = {}
    for key, value in pairs:
        if key in out:
            raise ValueError(f'"{key}" appears twice in the same block')
        out[key] = value
    return out


def ip(value):
    if not isinstance(value, str):
        raise ValueError
    return ipaddress.IPv4Address(value.strip())


try:
    with open(sys.argv[1], encoding="utf-8-sig") as f:
        data = json.load(f, object_pairs_hook=no_duplicates)
except OSError as e:
    sys.exit(f"  Can't read the file: {e.strerror}")
except json.JSONDecodeError as e:
    sys.exit(f"  Not valid JSON, line {e.lineno} column {e.colno}: {e.msg}")
except ValueError as e:
    sys.exit(f"  {e}")

if not isinstance(data, dict) or not isinstance(data.get("ports"), list) or not data["ports"]:
    sys.exit('  The file needs a "ports" list with at least one port in it.')
for key in sorted(set(data) - {"ports"}):
    errors.append(f'unknown setting "{key}" next to "ports"')

rows = []
for number, entry in enumerate(data["ports"], 1):
    where = f"port entry {number}"
    if not isinstance(entry, dict):
        errors.append(f"{where}: must be a {{ }} block")
        continue

    def bad(message):
        errors.append(f"{where}: {message}")

    port, name, mode = entry.get("port"), entry.get("name", ""), entry.get("mode")
    if isinstance(port, str) and port.strip() and port.isprintable():
        port = port.strip()
        where += f" ({port})"
    else:
        bad('"port" is missing or not text')
        port = ""
    if not isinstance(name, str) or not (name.isprintable()):
        bad('"name" must be plain text')
        name = ""
    for key in sorted(set(entry) - KEYS):
        bad(f'unknown setting "{key}"')

    address = prefix = gateway = dns = ""
    if mode == "dhcp":
        for key in ("address", "gateway", "dns"):
            if entry.get(key):
                bad(f'"{key}" can\'t be used with dhcp')
    elif mode == "static":
        iface = None
        raw = entry.get("address")
        try:
            if not isinstance(raw, str):
                raise ValueError
            host, slash, bits = raw.strip().partition("/")
            if not slash:
                bits = "24"
            if not (bits.isascii() and bits.isdigit() and 1 <= int(bits) <= 30):
                raise ValueError
            iface = ipaddress.IPv4Interface(f"{host}/{int(bits)}")
        except ValueError:
            bad(f'"address" must look like 192.168.76.10/24 (got {json.dumps(raw)})')
        if iface:
            net = iface.network
            if iface.ip in (net.network_address, net.broadcast_address):
                bad(f"{iface} is the network or broadcast address")
            address, prefix = str(iface.ip), str(net.prefixlen)
        if entry.get("gateway"):
            try:
                gw = ip(entry["gateway"])
                gateway = str(gw)
                if iface and (gw not in iface.network or gw == iface.ip):
                    bad(f"gateway {gw} must be a different address inside {iface.network}")
            except ValueError:
                bad('"gateway" is not a valid IPv4 address')
        servers = entry.get("dns") or []
        if isinstance(servers, str):
            servers = [servers]
        try:
            dns = " ".join(str(ip(s)) for s in servers)
        except (ValueError, TypeError):
            bad('"dns" must be a list of IPv4 addresses')
    else:
        bad('"mode" must be "dhcp" or "static"')
    rows.append((port, mode, address, prefix, gateway, dns, name))

if errors:
    sys.exit("\n".join("  " + e for e in errors))
for row in rows:
    print("\x1f".join(row))
PY
}

# --- Options -----------------------------------------------------------------

profile="" dry_run=0 args=("$@")
while (( $# )); do
    case $1 in
        --profile)   [[ -n ${2:-} ]] || die "--profile needs a JSON file, e.g. --profile network.json"
                     profile=$2; shift 2 ;;
        --profile=*) profile=${1#*=}
                     [[ -n $profile ]] || die "--profile needs a JSON file, e.g. --profile network.json"
                     shift ;;
        --dry-run)   dry_run=1; shift ;;
        -h|--help)   usage; exit 0 ;;
        *)           usage >&2; die "Unknown option: $1" ;;
    esac
done
(( ! dry_run )) || [[ -n $profile ]] || die "--dry-run only works with --profile."
[[ -z $profile || -f $profile ]] || die "Profile not found: $profile"

# --- Setup -------------------------------------------------------------------

command -v nmcli >/dev/null || die "nmcli not found. Install it with: sudo apt install network-manager"

if (( EUID != 0 && ! dry_run )); then
    echo "Changing network settings needs admin rights."
    exec sudo env SSH_CONNECTION="${SSH_CONNECTION:-}" bash "$0" "${args[@]}"
fi

[[ $(nmcli -t -f RUNNING general 2>/dev/null) == running ]] || die "NetworkManager is not running."

mapfile -t ports < <(nmcli -t -e no -f DEVICE,TYPE device status | awk -F: '$2 == "ethernet" {print $1}' | sort)
(( ${#ports[@]} )) || die "No ethernet ports found."

# --- Profile mode ------------------------------------------------------------

if [[ -n $profile ]]; then
    command -v python3 >/dev/null || die "--profile needs python3. Install it with: sudo apt install python3"
    rows=$(read_profile "$profile") || die "$profile has problems (listed above). Nothing changed."

    # Match every entry to a real port before changing anything.
    devs=() modes=() addrs=() prefixes=() gws=() dnss=() labels=()
    problems=0
    while IFS=$'\x1f' read -r port mode addr prefix gw dns name; do
        dev=""
        for p in "${ports[@]}"; do
            if [[ $p == "$port" || $(mac_of "$p") == "${port,,}" ]]; then dev=$p; break; fi
        done
        if [[ -z $dev ]]; then
            echo "  No ethernet port called $port. Found: ${ports[*]}" >&2
            problems=1
            continue
        fi
        if [[ " ${devs[*]} " == *" $dev "* ]]; then
            echo "  $dev is listed more than once." >&2
            problems=1
            continue
        fi
        if is_unmanaged "$dev"; then
            echo "  $dev: $unmanaged_help" >&2
            problems=1
        fi
        devs+=("$dev") modes+=("$mode") addrs+=("$addr") prefixes+=("$prefix")
        gws+=("$gw") dnss+=("$dns") labels+=("${name:-$dev}")
    done <<< "$rows"
    (( ! problems )) || die "$profile doesn't match this computer (see above). Nothing changed."

    echo
    echo "Plan from $profile:"
    printf '  %-16s %-14s %-20s %-16s %s\n' NAME PORT "NEW IP" GATEWAY DNS
    for i in "${!devs[@]}"; do
        if [[ ${modes[$i]} == static ]]; then
            printf '  %-16s %-14s %-20s %-16s %s\n' "${labels[$i]}" "${devs[$i]}" \
                "${addrs[$i]}/${prefixes[$i]}" "${gws[$i]:-none}" "${dnss[$i]:-none}"
        else
            printf '  %-16s %-14s %-20s %-16s %s\n' "${labels[$i]}" "${devs[$i]}" DHCP automatic automatic
        fi
    done
    echo

    for i in "${!devs[@]}"; do
        warn_ssh "${devs[$i]}"
        if [[ ${modes[$i]} == static ]]; then
            # Compare with the profile's other static ports, then with every
            # port whose address is not about to be replaced by the profile.
            replaced=()
            for j in "${!devs[@]}"; do
                [[ ${modes[$j]} == static ]] && replaced+=("${devs[$j]}")
                (( j > i )) && [[ ${modes[$j]} == static ]] || continue
                small=$(( prefixes[i] < prefixes[j] ? prefixes[i] : prefixes[j] ))
                if same_net "${addrs[$i]}" "${addrs[$j]}" "$small"; then
                    echo "WARNING: ${devs[$i]} and ${devs[$j]} are set to overlapping subnets."
                    echo "         Traffic may go out the wrong port."
                fi
            done
            warn_overlap "${devs[$i]}" "${addrs[$i]}" "${prefixes[$i]}" "${replaced[@]}"
        fi
    done

    if (( dry_run )); then
        echo "The profile is valid. Dry run: nothing changed."
        exit 0
    fi

    # Finish every port even if an SSH session drops partway through.
    trap '' HUP
    failed=()
    for i in "${!devs[@]}"; do
        echo "--- ${labels[$i]} (${devs[$i]})"
        apply_port "${devs[$i]}" "${modes[$i]}" "${addrs[$i]}" "${prefixes[$i]}" \
            "${gws[$i]}" "${dnss[$i]}" || failed+=("${labels[$i]} (${devs[$i]})")
        echo
    done
    if (( ${#failed[@]} )); then
        echo "Set up $(( ${#devs[@]} - ${#failed[@]} )) of ${#devs[@]} ports. Failed:" >&2
        printf '  %s\n' "${failed[@]}" >&2
        exit 1
    fi
    echo "All ${#devs[@]} ports are set up."
    exit 0
fi

# --- Menu mode ---------------------------------------------------------------

echo
echo "Ethernet ports:"
printf '  %-3s %-14s %-19s %-7s %s\n' "#" PORT MAC CABLE "CURRENT IP"
for i in "${!ports[@]}"; do
    p=${ports[$i]}
    cable=no
    has_link "$p" && cable=yes
    addrs=$(current_ips "$p")
    printf '  %-3s %-14s %-19s %-7s %s\n' "$((i + 1))" "$p" "$(mac_of "$p")" "$cable" "${addrs:-none}"
done
echo

while :; do
    ask "Port to change [1-${#ports[@]}, q to quit]: " n
    [[ $n == [qQ] ]] && exit 0
    [[ $n =~ ^[1-9][0-9]?$ ]] && (( n <= ${#ports[@]} )) && break
    echo "  Enter a number from the list."
done
dev=${ports[$((n - 1))]}
is_unmanaged "$dev" && die "$dev: $unmanaged_help"

echo
echo "  1) Static IP"
echo "  2) DHCP (automatic)"
while :; do
    ask "Mode for $dev [1-2]: " choice
    [[ $choice == [12] ]] && break
done
mode=dhcp
[[ $choice == 1 ]] && mode=static

addr="" prefix="" gw="" dns=""
if [[ $mode == static ]]; then
    while :; do
        ask "IP address (e.g. 192.168.76.10 or 192.168.76.10/24): " input
        addr=${input%%/*}
        prefix=24
        [[ $input == */* ]] && prefix=${input#*/}
        valid_ip "$addr" || { echo "  Not a valid IPv4 address."; continue; }
        [[ $prefix =~ ^[1-9][0-9]?$ ]] && (( prefix <= 30 )) || { echo "  Prefix must be 1-30."; continue; }
        host=$(( $(ip_to_int "$addr") & ~$(mask_of "$prefix") & 0xFFFFFFFF ))
        if (( host == 0 || host == (0xFFFFFFFF >> prefix) )); then
            echo "  That is the network or broadcast address. Pick another."
            continue
        fi
        break
    done

    while :; do
        ask "Gateway (press Enter for none): " gw
        [[ -z $gw ]] && break
        valid_ip "$gw" || { echo "  Not a valid IPv4 address."; continue; }
        [[ $gw != "$addr" ]] || { echo "  Gateway can't be this port's own address."; continue; }
        same_net "$gw" "$addr" "$prefix" || { echo "  Gateway must be inside $addr/$prefix."; continue; }
        break
    done

    while :; do
        ask "DNS servers, separated by spaces (press Enter for none): " dns
        ok=1
        for d in ${dns//,/ }; do valid_ip "$d" || ok=0; done
        (( ok )) && break
        echo "  One of those is not a valid IPv4 address."
    done
    dns=$(echo ${dns//,/ })
    echo
    warn_overlap "$dev" "$addr" "$prefix"
fi
warn_ssh "$dev"

echo
echo "About to change $dev:"
echo "  Current IP: $(current_ips "$dev")"
if [[ $mode == static ]]; then
    echo "  New IP:     $addr/$prefix"
    echo "  Gateway:    ${gw:-none}"
    echo "  DNS:        ${dns:-none}"
else
    echo "  New IP:     automatic (DHCP)"
fi
confirm "Apply?" || { echo "Nothing changed."; exit 0; }
echo
apply_port "$dev" "$mode" "$addr" "$prefix" "$gw" "$dns"

