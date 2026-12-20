#!/bin/bash

##################################################################################
# Author: engageub                                                               #
# Description: This script lets you earn passive income by sharing your internet #
# connection. It also supports multiple proxies with multiple accounts.          #
# Script Name: Internet Income (Supports Proxies)                                #
# Script Link: https://github.com/engageub/InternetIncome                        #
# DISCLAIMER: This script is provided "as is" and without warranty of any kind.  #
# The author makes no warranties, express or implied, that this script is free of#
# errors, defects, or suitable for any particular purpose. The author shall not  #
# be liable for any damages suffered by any user of this script, whether direct, #
# indirect, incidental, consequential, or special, arising from the use of or    #
# inability to use this script or its documentation, even if the author has been #
# advised of the possibility of such damages.                                    #
##################################################################################

# Wipter resource limits (per container; edit these values here)
WIPTER_MEMORY_LIMIT="120m"
WIPTER_CPU_LIMIT="0.2"

######### DO NOT EDIT THE CODE BELOW UNLESS YOU KNOW WHAT YOU ARE DOING  #########
# Colours
RED="\033[0;31m"
GREEN="\033[0;32m"
YELLOW="\033[0;33m"
ORANGE="\033[38;5;130m"
NOCOLOUR="\033[0m"

# File names
properties_file="properties.conf"
banner_file="banner.jpg"
proxies_file="proxies.txt"
container_names_file="containernames.txt"
antgain_file="antgain.txt"
proxyrack_file="proxyrack.txt"
networks_file="networks.txt"
idlepay_data_folder="idlepay-data"
bitping_data_folder="bitping-data"
urnetwork_data_folder="urnetwork-data"
restart_file="restart.sh"
dns_resolver_file="resolv.conf"
earn_fm_config_file="earnfm_config.json"
redsocks_entrypoint_file="redsocks_entrypoint.sh"
traffmonetizer_data_folder="traffmonetizerdata"
titan_data_folder="titan-data"
bandwidth_sharing_data_folder="bandwidth-sharing-data"
netyield_data_folder="netyield-data"
proxybasexyz_data_folder="proxybasexyz-data"
ur_proxies_file="ur_proxies.txt"
idlepay_proxies_file="idlepay_proxies.txt"
proxybasexyz_proxies_file="proxybasexyz_proxies.txt"
ur_data_proxies_file="$urnetwork_data_folder/data-proxy/.urnetwork/proxy"
process_id_file="process.pid"
required_files=($banner_file $properties_file $restart_file)
files_to_be_removed=($earn_fm_config_file $dns_resolver_file $container_names_file $networks_file $ur_proxies_file $idlepay_proxies_file $proxybasexyz_proxies_file $ur_data_proxies_file $process_id_file $redsocks_entrypoint_file)
folders_to_be_removed=()
back_up_folders=($idlepay_data_folder $titan_data_folder $bitping_data_folder $urnetwork_data_folder $traffmonetizer_data_folder $bandwidth_sharing_data_folder $netyield_data_folder $proxybasexyz_data_folder)
back_up_files=($antgain_file $proxyrack_file)
container_pulled=false
docker_in_docker_detected=false
APPARMOR_PARAM=""

# Images already checked for existing direct-connection containers in this run (asked only once per image)
declare -A checked_images

docker_supports_apparmor() {
  sudo docker info --format '{{.SecurityOptions}}' 2>/dev/null | grep -qi 'apparmor'
}

apparmor_profile_loaded() {
  local profile="$1"
  if [ -r /sys/kernel/security/apparmor/profiles ]; then
    grep -qa "^${profile} " /sys/kernel/security/apparmor/profiles 2>/dev/null
  elif [ -e /sys/kernel/security/apparmor/profiles ]; then
    sudo grep -qa "^${profile} " /sys/kernel/security/apparmor/profiles 2>/dev/null
  else
    return 1
  fi
}

# Kernels with AppArmor af_unix mediation (Proxmox 9 / Debian 13 and similar) deny
# AF_UNIX socket creation under Docker's generated docker-default profile because it
# lacks an abi declaration. On affected hosts, load apparmor/docker-tun (ABI 4.0)
# and pass --security-opt apparmor=docker-tun; leave APPARMOR_PARAM empty elsewhere.
configure_apparmor() {
  local auto_install="${1:-false}"
  APPARMOR_PARAM=""

  if [ ! -e /sys/kernel/security/apparmor/profiles ]; then
    return 0
  fi
  if ! docker_supports_apparmor; then
    return 0
  fi
  if apparmor_profile_loaded "docker-tun"; then
    APPARMOR_PARAM="--security-opt apparmor=docker-tun"
    return 0
  fi

  local af_unix=""
  if [ -r /sys/kernel/security/apparmor/features/network/af_unix ]; then
    af_unix=$(cat /sys/kernel/security/apparmor/features/network/af_unix 2>/dev/null)
  elif [ -e /sys/kernel/security/apparmor/features/network/af_unix ]; then
    af_unix=$(sudo cat /sys/kernel/security/apparmor/features/network/af_unix 2>/dev/null)
  fi
  if [ "$af_unix" != "yes" ]; then
    return 0
  fi

  if [ "$auto_install" != true ]; then
    return 0
  fi

  local profile_src="$PWD/apparmor/docker-tun"
  local aa_parser=""
  aa_parser=$(PATH="$PATH:/usr/sbin:/sbin" command -v apparmor_parser 2>/dev/null)
  if [ -f "$profile_src" ] && [ -n "$aa_parser" ]; then
    if sudo "$aa_parser" -r "$profile_src" >/dev/null 2>&1 && apparmor_profile_loaded "docker-tun"; then
      if [ -d /etc/apparmor.d ]; then
        sudo cp "$profile_src" /etc/apparmor.d/docker-tun >/dev/null 2>&1 || true
        sudo "$aa_parser" -r -W /etc/apparmor.d/docker-tun >/dev/null 2>&1 || true
      fi
      APPARMOR_PARAM="--security-opt apparmor=docker-tun"
      echo -e "${GREEN}Loaded docker-tun AppArmor profile for AF_UNIX compatibility.${NOCOLOUR}"
    else
      echo -e "${YELLOW}Warning: AppArmor af_unix mediation is active, but loading docker-tun failed. Continuing with Docker default profile. See apparmor/README.md.${NOCOLOUR}"
    fi
  else
    echo -e "${YELLOW}Warning: AppArmor af_unix mediation is active, but docker-tun could not be loaded automatically. Continuing with Docker default profile. See apparmor/README.md.${NOCOLOUR}"
  fi
}

# Format seconds into human-readable duration (e.g. 1m 23s or 45s)
format_duration() {
  local total_seconds=$1
  local minutes=$((total_seconds / 60))
  local seconds=$((total_seconds % 60))
  if [ "$minutes" -gt 0 ]; then
    printf "%dm %ds" "$minutes" "$seconds"
  else
    printf "%ds" "$seconds"
  fi
}

#Unique Id
UNIQUE_ID=`cat /dev/urandom | LC_ALL=C tr -dc 'a-f0-9' | dd bs=1 count=32 2>/dev/null`

# Use banner if exists (printed once, no animation delay)
if [ -f "$banner_file" ]; then
  echo -e "${GREEN}"
  cat "$banner_file"
  echo -e "${NOCOLOUR}"
fi

# Check if a container with name already exists
# Existing direct-connection containers of the same image are deleted only after confirmation.
check_container_exists() {
  local container_name="$1"
  local image="$2"

  WATCH_TOWER_LABEL=""
  # Only floating app image tags are eligible for scoped auto-updates.
  case "${image##*:}" in
    latest|arm64v8|arm32v7)
      if [ "$AUTO_UPDATE_CONTAINERS" = true ]; then
        WATCH_TOWER_LABEL="--label=com.centurylinklabs.watchtower.scope=$UNIQUE_ID"
      fi
      ;;
  esac
  if [ -z "$container_name" ]; then
    echo -e "${RED}Error: container_name is required. Exiting..${NOCOLOUR}"
    exit 1
  fi
  if sudo docker inspect --type container "$container_name" >/dev/null 2>&1; then
    echo -e "${RED}A container with name $container_name already exists. Exiting..${NOCOLOUR}"
    exit 1
  fi
  if [ -n "$image" ] && [[ -z "${checked_images[$image]}" ]]; then
    # Remember the image so the prompt is not shown again for the next containers of the same image
    checked_images["$image"]=1
    local matched_names=()
    local matched_images=()
    local cname container_image
    while IFS='|' read -r cname container_image; do
      [[ -z "$cname" || "$cname" == *"$UNIQUE_ID"* ]] && continue
      matched_names+=("$cname")
      matched_images+=("$container_image")
    done < <(sudo docker ps --filter "ancestor=$image" --filter "network=bridge" --format '{{.Names}}|{{.Image}}')

    if [ ${#matched_names[@]} -gt 0 ]; then
      echo -e "${YELLOW}The following existing direct-connection containers were found:${NOCOLOUR}"
      local idx
      for idx in "${!matched_names[@]}"; do
        echo -e "${YELLOW}  Name:${NOCOLOUR} ${matched_names[$idx]} ${YELLOW}Image:${NOCOLOUR} ${matched_images[$idx]}"
      done
      echo -e "${YELLOW}Do you want to delete these containers? (yes/no)${NOCOLOUR}"
      local choice=""
      if ! read -r -t 60 choice </dev/tty; then
        echo -e "${RED}No response within 60 seconds. Skipping container deletion.${NOCOLOUR}"
      else
        case "$choice" in
          yes|y|Y)
            for cname in "${matched_names[@]}"; do
              if sudo docker rm -f "$cname"; then
                echo -e "${GREEN}Deleted container $cname successfully.${NOCOLOUR}"
              else
                echo -e "${RED}Failed to delete container $cname. Exiting..${NOCOLOUR}"
                exit 1
              fi
            done
            ;;
          *) echo -e "${YELLOW}Skipping container deletion.${NOCOLOUR}" ;;
        esac
      fi
    fi
  fi
  echo "$container_name" | tee -a "$container_names_file"
}

# Validate proxies format
validate_proxies() {
  local lineno=0
  local proxy
  while IFS= read -r proxy || [[ -n "$proxy" ]]; do
    ((lineno++))
    [[ -z "$proxy" || "$proxy" == \#* ]] && continue
    local valid=false
    # Strip whitespace
    proxy=$(echo "$proxy" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    # Must have a protocol
    if echo "$proxy" | grep -qE "^[a-zA-Z0-9+-]+://"; then
      local protocol="${proxy%%://*}"
      protocol=$(echo "$protocol" | tr '[:upper:]' '[:lower:]')
      local rest="${proxy#*://}"
      # Split on last @ to handle special chars (including @) in passwords
      local hostport credentials
      if echo "$rest" | grep -q "@"; then
        hostport="${rest##*@}"
        credentials="${rest%@*}"
      else
        hostport="$rest"
        credentials=""
      fi
      # Validate host:port
      if echo "$hostport" | grep -qE "^[a-zA-Z0-9._-]+:[0-9]{1,5}$"; then
        local port="${hostport##*:}"
        if (( port >= 1 && port <= 65535 )); then
          case "$protocol" in
            http|https)
              [[ -z "$credentials" ]] && valid=true
              if [[ -n "$credentials" ]]; then
                local user="${credentials%%:*}"
                local pass="${credentials#*:}"
                [[ -n "$user" && "$credentials" == *":"* && -n "$pass" ]] && valid=true
              fi
              ;;
            socks4|socks4a)
              [[ -z "$credentials" || -n "$credentials" ]] && valid=true
              ;;
            socks5|socks5h)
              [[ -z "$credentials" ]] && valid=true
              if [[ -n "$credentials" ]]; then
                local user="${credentials%%:*}"
                local pass="${credentials#*:}"
                [[ -n "$user" && "$credentials" == *":"* && -n "$pass" ]] && valid=true
              fi
              ;;
            ss)
              if [[ -n "$credentials" ]]; then
                local method="${credentials%%:*}"
                local pass="${credentials#*:}"
                [[ -n "$method" && "$credentials" == *":"* && -n "$pass" ]] && valid=true
                echo "$credentials" | grep -qE "^[A-Za-z0-9+/=]+$" && valid=true
              fi
              ;;
          esac
        fi
      fi
    fi
    if [[ "$valid" == false ]]; then
      echo -e "${RED}Error: Invalid proxy format on line ${lineno}: '${proxy}'${NOCOLOUR}"
      echo -e "${RED}Expected: protocol://host:port or protocol://user:password@IP:PORT (Valid protocols: http, https, socks4, socks4a, socks5, socks5h, ss)${NOCOLOUR}"
      exit 1
    fi
  done < "$proxies_file"
}

# Check if hostname should be enabled on tun containers
is_hostname_enabled() {
  [[ $WIPTER_EMAIL && $WIPTER_PASSWORD ]] && return 0
  [[ $NETYIELD_API_KEY ]] && return 0
  return 1
}

# Check if any aggregate proxy-mode app is enabled
is_proxy_mode_enabled() {
  [[ $IDLEPAY_KEY || -f "$PWD/$idlepay_data_folder/data/config.json" ]] && return 0
  [[ $PROXYBASEXYZ_MNEMONIC && "$PROXYBASEXYZ_PROXY_MODE" = true ]] && return 0
  [[ $UR_AUTH_TOKEN && "$UR_NETWORK_PROXY_MODE" = true ]] && return 0
  [[ $EARN_FM_API && "$USE_EARN_FM_FLEETSHARE" = true ]] && return 0
  return 1
}

# Check if any enabled app requires per-proxy tun containers
is_tun_required() {
  [[ $BITPING_EMAIL && $BITPING_PASSWORD ]] && return 0
  [[ $REPOCKET_API ]] && return 0
  [[ $TRAFFMONETIZER_TOKEN ]] && return 0
  [[ $UR_AUTH_TOKEN && "$UR_NETWORK_PROXY_MODE" != true ]] && return 0
  [[ $PROXYBASEXYZ_MNEMONIC && "$PROXYBASEXYZ_PROXY_MODE" != true ]] && return 0
  [[ $EARN_FM_API && "$USE_EARN_FM_FLEETSHARE" != true ]] && return 0
  [[ $NETYIELD_API_KEY ]] && return 0
  [[ $PROXYRACK_API ]] && return 0
  [[ $PROXYBASE_ACCOUNT_ID ]] && return 0
  [[ $IPROYALS_EMAIL && $IPROYALS_PASSWORD ]] && return 0
  [[ $WIPTER_EMAIL && $WIPTER_PASSWORD ]] && return 0
  [[ $TITAN_HASH ]] && return 0
  [[ $ANTGAIN_API_KEY ]] && return 0
  [[ $PEER2PROFIT_EMAIL ]] && return 0
  [[ $WIZARD_GAIN_EMAIL ]] && return 0
  [[ $PACKETSHARE_EMAIL && $PACKETSHARE_PASSWORD ]] && return 0
  [[ $PACKETSTREAM_CID ]] && return 0
  [[ $PROXYLITE_USER_ID ]] && return 0
  [[ "$TREES_ENABLED" == true ]] && return 0
  [[ ( $BANDWIDTH_SHARING_EMAIL && $BANDWIDTH_SHARING_PASSWORD ) || -f "$PWD/$bandwidth_sharing_data_folder/com.bandwidth-app.desktop/device.json" ]] && return 0
  return 1
}

# Start all containers
start_containers() {

  local i=$1
  local proxy=$2
  local DNS_VOLUME="--mount type=bind,source=$PWD/$dns_resolver_file,target=/etc/resolv.conf,readonly"
  local TUN_DNS_VOLUME

  if [ "$container_pulled" = false ]; then
    # For users with Docker-in-Docker, the PWD path is on the host where Docker is installed.
    # The files are created in the same path as the inner Docker path.
    printf 'nameserver 8.8.8.8\nnameserver 8.8.4.4\nnameserver 1.1.1.1\nnameserver 1.0.0.1\n' > $dns_resolver_file;
    if [ ! -f $dns_resolver_file ]; then
      echo -e "${RED}There is a problem creating resolver file. Exiting..${NOCOLOUR}";
      exit 1;
    fi
    sudo docker pull docker:cli
    if sudo docker run --rm $APPARMOR_PARAM --mount type=bind,source=$PWD,target=/output docker:cli sh -c "if [ ! -f /output/$dns_resolver_file ]; then exit 0; else exit 1; fi"; then
      docker_in_docker_detected=true
    fi
    sudo docker run --rm $APPARMOR_PARAM --mount type=bind,source=$PWD,target=/output docker:cli sh -c "if [ ! -f /output/$dns_resolver_file ]; then printf 'nameserver 8.8.8.8\nnameserver 8.8.4.4\nnameserver 1.1.1.1\nnameserver 1.0.0.1\n' > /output/$dns_resolver_file; printf 'Docker-in-Docker is detected. The script runs with limited features.\nThe files and folders are created in the same path on the host where your parent docker is installed.\n'; fi"
  fi

  if [[ "$ENABLE_LOGS" != true ]]; then
    LOGS_PARAM="--log-driver none"
    TUN_LOG_PARAM="silent"
  else
    LOGS_PARAM="--log-driver=json-file --log-opt max-size=100k"
    TUN_LOG_PARAM="debug"
  fi

  if [[ $i && $proxy ]]; then
    NETWORK_TUN="--network=container:tun$UNIQUE_ID$i"
    local HOST_NAME=""
    if is_hostname_enabled; then
      HOST_NAME="--hostname $DEVICE_NAME$i"
    fi

    echo -e "${YELLOW}Starting Proxy container..${NOCOLOUR}"
    # Starting tun containers
    # Resolve which tunnel engine to use based on TUNNEL_METHOD:
    #   auto      -> pick automatically (default, keeps original behavior)
    #   tun2socks -> force xjasonlyu/tun2socks (full IP tunnel)
    #   tun2proxy -> force tun2proxy (full IP tunnel, supports DNS over HTTPS)
    #   redsocks  -> lightweight TCP-only SOCKS/HTTP redirector
    tunnel_method=$(echo "${TUNNEL_METHOD:-auto}" | tr '[:upper:]' '[:lower:]')
    case "$tunnel_method" in
      auto|tun2socks|tun2proxy|redsocks) ;;
      *)
        echo -e "${RED}Invalid TUNNEL_METHOD '$TUNNEL_METHOD'. Use auto, tun2socks, tun2proxy or redsocks. Exiting..${NOCOLOUR}"
        exit 1
        ;;
    esac

    if [ "$tunnel_method" = "auto" ]; then
      if [[ "$USE_SOCKS5_DNS" == "true" && "$proxy" == socks5://* ]]; then
        tun_engine="hev"
      elif [[ "$proxy" =~ ^(http|https|socks4|socks5):// ]]; then
        tun_engine="tun2proxy"
      else
        tun_engine="tun2socks"
      fi
    else
      tun_engine="$tunnel_method"
    fi

    # DNS handling per engine
    TUN_DNS_VOLUME=""
    DNS_OPTION=""
    if [ "$tun_engine" = "tun2proxy" ]; then
      if [ "$USE_DNS_OVER_HTTPS" = true ]; then
        DNS_OPTION="--dns over-tcp"
      else
        DNS_OPTION="--dns virtual"
      fi
    else
      TUN_DNS_VOLUME="$DNS_VOLUME"
    fi

    if [ "$container_pulled" = false ]; then
      case "$tun_engine" in
        hev)       sudo docker pull ghcr.io/heiher/hev-socks5-tunnel:2.21.0 ;;
        tun2proxy) sudo docker pull ghcr.io/tun2proxy/tun2proxy:v0.8.10 ;;
        tun2socks) sudo docker pull xjasonlyu/tun2socks:v2.7.0 ;;
        redsocks)
          sudo docker pull alpine:3.20
          # Generic redsocks launcher; reads the proxy details from env vars at runtime.
          cat > "$redsocks_entrypoint_file" <<'RSEOF'
#!/bin/sh
set -e
apk add --no-cache redsocks iptables >/dev/null 2>&1 || { echo "redsocks install failed"; exit 1; }
RS_LOCAL_PORT=12345
if [ "$ENABLE_LOGS" = "true" ]; then RS_LOG="on"; else RS_LOG="off"; fi
{
  echo "base {"
  echo "  log_debug = $RS_LOG;"
  echo "  log_info = $RS_LOG;"
  echo "  log = \"stderr\";"
  echo "  daemon = off;"
  echo "  redirector = iptables;"
  echo "}"
  echo "redsocks {"
  echo "  local_ip = 0.0.0.0;"
  echo "  local_port = $RS_LOCAL_PORT;"
  echo "  ip = $PROXY_HOST;"
  echo "  port = $PROXY_PORT;"
  echo "  type = $PROXY_TYPE;"
  if [ -n "$PROXY_USER" ]; then
    echo "  login = \"$PROXY_USER\";"
    echo "  password = \"$PROXY_PASS\";"
  fi
  echo "}"
} > /etc/redsocks.conf
PROXY_IP=$(getent hosts "$PROXY_HOST" | awk '{print $1; exit}')
[ -z "$PROXY_IP" ] && PROXY_IP="$PROXY_HOST"
iptables -t nat -N REDSOCKS 2>/dev/null || iptables -t nat -F REDSOCKS
for net in 0.0.0.0/8 10.0.0.0/8 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 224.0.0.0/4 240.0.0.0/4; do
  iptables -t nat -A REDSOCKS -d "$net" -j RETURN
done
iptables -t nat -A REDSOCKS -d "$PROXY_IP" -j RETURN
iptables -t nat -A REDSOCKS -p tcp -j REDIRECT --to-ports $RS_LOCAL_PORT
iptables -t nat -A OUTPUT -p tcp -j REDSOCKS
exec redsocks -c /etc/redsocks.conf
RSEOF
          ;;
      esac
    fi
    if [ "$tun_engine" = "hev" ]; then
      SOCKS_PROXY=$proxy
      SOCKS_NO_SCHEME="${SOCKS_PROXY#socks5://}"
      if [[ "$SOCKS_NO_SCHEME" == *@* ]]; then
        SOCKS_CREDS="${SOCKS_NO_SCHEME%@*}"
        SOCKS_HOSTPORT="${SOCKS_NO_SCHEME##*@}"
        SOCKS_USER="${SOCKS_CREDS%%:*}"
        SOCKS_PASS="${SOCKS_CREDS#*:}"
      else
        SOCKS_HOSTPORT="$SOCKS_NO_SCHEME"
        SOCKS_USER=""
        SOCKS_PASS=""
      fi
      SOCKS_ADDR="${SOCKS_HOSTPORT%%:*}"
      SOCKS_PORT="${SOCKS_HOSTPORT##*:}"
      if [[ "$ENABLE_LOGS" != true ]]; then
        TUN_LOG_PARAM="warn"
      fi
      check_container_exists tun$UNIQUE_ID$i
      if CONTAINER_ID=$(sudo docker run --name tun$UNIQUE_ID$i $HOST_NAME $LOGS_PARAM $TUN_DNS_VOLUME $APPARMOR_PARAM --restart=always -e LOG_LEVEL=$TUN_LOG_PARAM --mount type=bind,source=/dev/net/tun,target=/dev/net/tun --sysctl net.ipv6.conf.all.disable_ipv6=1 --sysctl net.ipv6.conf.default.disable_ipv6=1 --cap-add=NET_ADMIN -e SOCKS5_ADDR="$SOCKS_ADDR" -e SOCKS5_PORT="$SOCKS_PORT" -e SOCKS5_USERNAME="$SOCKS_USER" -e SOCKS5_PASSWORD="$SOCKS_PASS" -e ICMP='reply' -d --no-healthcheck ghcr.io/heiher/hev-socks5-tunnel:2.21.0); then
        echo -e "${GREEN}Container tun$UNIQUE_ID$i started successfully.${NOCOLOUR}"
      else
        echo -e "${RED}Failed to start container for proxy. Exiting..${NOCOLOUR}"
        exit 1
      fi
    elif [ "$tun_engine" = "tun2proxy" ]; then
      if ! [[ "$proxy" =~ ^(http|https|socks4|socks5):// ]]; then
        echo -e "${RED}tun2proxy supports http/https/socks4/socks5 proxies only. Got: $proxy. Exiting..${NOCOLOUR}"
        exit 1
      fi
      if [[ "$ENABLE_LOGS" != true ]]; then
        TUN_LOG_PARAM="off"
      else
        TUN_LOG_PARAM="trace"
      fi
      check_container_exists tun$UNIQUE_ID$i
      if CONTAINER_ID=$(sudo docker run --name tun$UNIQUE_ID$i $HOST_NAME $LOGS_PARAM $APPARMOR_PARAM --restart=always --mount type=bind,source=/dev/net/tun,target=/dev/net/tun --sysctl net.ipv6.conf.all.disable_ipv6=1 --sysctl net.ipv6.conf.default.disable_ipv6=1 --cap-add=NET_ADMIN -d ghcr.io/tun2proxy/tun2proxy:v0.8.10 $DNS_OPTION --proxy $proxy --verbosity $TUN_LOG_PARAM); then
        echo -e "${GREEN}Container tun$UNIQUE_ID$i started successfully.${NOCOLOUR}"
      else
        echo -e "${RED}Failed to start container for proxy. Exiting..${NOCOLOUR}"
        exit 1
      fi
    elif [ "$tun_engine" = "redsocks" ]; then
      RS_SCHEME="${proxy%%://*}"
      RS_REST="${proxy#*://}"
      if [[ "$RS_REST" == *@* ]]; then
        RS_CREDS="${RS_REST%@*}"
        RS_HOSTPORT="${RS_REST##*@}"
        RS_USER="${RS_CREDS%%:*}"
        RS_PASS="${RS_CREDS#*:}"
      else
        RS_HOSTPORT="$RS_REST"
        RS_USER=""
        RS_PASS=""
      fi
      RS_HOST="${RS_HOSTPORT%%:*}"
      RS_PORT="${RS_HOSTPORT##*:}"
      case "$RS_SCHEME" in
        socks5|socks5h) RS_TYPE="socks5" ;;
        socks4|socks4a) RS_TYPE="socks4" ;;
        http|https)     RS_TYPE="http-connect" ;;
        *)
          echo -e "${RED}redsocks supports socks5/socks4/http proxies only. Got: $proxy. Exiting..${NOCOLOUR}"
          exit 1
          ;;
      esac
      check_container_exists tun$UNIQUE_ID$i
      if CONTAINER_ID=$(sudo docker run --name tun$UNIQUE_ID$i $HOST_NAME $LOGS_PARAM $TUN_DNS_VOLUME $APPARMOR_PARAM --restart=always --sysctl net.ipv6.conf.all.disable_ipv6=1 --sysctl net.ipv6.conf.default.disable_ipv6=1 --cap-add=NET_ADMIN -e PROXY_TYPE="$RS_TYPE" -e PROXY_HOST="$RS_HOST" -e PROXY_PORT="$RS_PORT" -e PROXY_USER="$RS_USER" -e PROXY_PASS="$RS_PASS" -e ENABLE_LOGS="$ENABLE_LOGS" --mount type=bind,source=$PWD/$redsocks_entrypoint_file,target=/entrypoint.sh,readonly -d alpine:3.20 sh /entrypoint.sh); then
        echo -e "${GREEN}Container tun$UNIQUE_ID$i started successfully.${NOCOLOUR}"
      else
        echo -e "${RED}Failed to start container for proxy. Exiting..${NOCOLOUR}"
        exit 1
      fi
    else
      check_container_exists tun$UNIQUE_ID$i
      if CONTAINER_ID=$(sudo docker run --name tun$UNIQUE_ID$i $HOST_NAME $LOGS_PARAM $TUN_DNS_VOLUME $APPARMOR_PARAM --restart=always -e LOGLEVEL=$TUN_LOG_PARAM -e PROXY=$proxy --mount type=bind,source=/dev/net/tun,target=/dev/net/tun --sysctl net.ipv6.conf.all.disable_ipv6=1 --sysctl net.ipv6.conf.default.disable_ipv6=1 --cap-add=NET_ADMIN -d xjasonlyu/tun2socks:v2.7.0); then
        echo -e "${GREEN}Container tun$UNIQUE_ID$i started successfully.${NOCOLOUR}"
      else
        echo -e "${RED}Failed to start container for proxy. Exiting..${NOCOLOUR}"
        exit 1
      fi
    fi
  fi

  # Starting BitPing container
  if [[ $BITPING_EMAIL && $BITPING_PASSWORD ]]; then
    echo -e "${YELLOW}Starting Bitping container..${NOCOLOUR}"
    if [ "$container_pulled" = false ]; then
      sudo docker pull bitping/bitpingd:latest
    fi
    # Create bitping folder
    mkdir -p $PWD/$bitping_data_folder/data$i/.bitpingd
    sudo chmod -R 777 $PWD/$bitping_data_folder/data$i/.bitpingd
    check_container_exists bitping$UNIQUE_ID$i bitping/bitpingd:latest
    if CONTAINER_ID=$(sudo docker run -d $WATCH_TOWER_LABEL --name bitping$UNIQUE_ID$i --restart=always $NETWORK_TUN $LOGS_PARAM $DNS_VOLUME $APPARMOR_PARAM --mount type=bind,source=$PWD/$bitping_data_folder/data$i/.bitpingd,target=/root/.bitpingd -e BITPING_EMAIL=$BITPING_EMAIL -e BITPING_PASSWORD=$BITPING_PASSWORD bitping/bitpingd:latest); then
      echo -e "${GREEN}Container bitping$UNIQUE_ID$i started successfully.${NOCOLOUR}"
    else
      echo -e "${RED}Failed to start container for BitPing. Exiting..${NOCOLOUR}"
      exit 1
    fi
  else
    if [[ "$container_pulled" == false && "$ENABLE_LOGS" == true ]]; then
      echo -e "${ORANGE}BitPing Node is not enabled. Ignoring BitPing..${NOCOLOUR}"
    fi
  fi

  # Starting Repocket container
  if [[ $REPOCKET_API ]]; then
    echo -e "${YELLOW}Starting Repocket container..${NOCOLOUR}"
    if [ "$container_pulled" = false ]; then
      sudo docker pull repocket/repocket:latest
    fi

    check_container_exists repocket$UNIQUE_ID$i repocket/repocket:latest
    if CONTAINER_ID=$(sudo docker run -d $WATCH_TOWER_LABEL --name repocket$UNIQUE_ID$i --restart=always $NETWORK_TUN $LOGS_PARAM $DNS_VOLUME $APPARMOR_PARAM -e RP_API_KEY=$REPOCKET_API repocket/repocket:latest); then
      echo -e "${GREEN}Container repocket$UNIQUE_ID$i started successfully.${NOCOLOUR}"
    else
      echo -e "${RED}Failed to start container for Repocket. Exiting..${NOCOLOUR}"
      exit 1
    fi
  else
    if [[ "$container_pulled" == false && "$ENABLE_LOGS" == true ]]; then
      echo -e "${ORANGE}Repocket API is not configured. Ignoring Repocket..${NOCOLOUR}"
    fi
  fi

  # Starting Earn FM container
  if [[ $EARN_FM_API && "$USE_EARN_FM_FLEETSHARE" != true ]]; then
    echo -e "${YELLOW}Starting EarnFM container..${NOCOLOUR}"
    if [ "$container_pulled" = false ]; then
      sudo docker pull earnfm/earnfm-client:latest
    fi
    check_container_exists earnfm$UNIQUE_ID$i earnfm/earnfm-client:latest
    if CONTAINER_ID=$(sudo docker run -d $WATCH_TOWER_LABEL --name earnfm$UNIQUE_ID$i --restart=always $NETWORK_TUN $LOGS_PARAM $DNS_VOLUME $APPARMOR_PARAM -e EARNFM_TOKEN=$EARN_FM_API earnfm/earnfm-client:latest); then
      echo -e "${GREEN}Container earnfm$UNIQUE_ID$i started successfully.${NOCOLOUR}"
    else
      echo -e "${RED}Failed to start container for EarnFM. Exiting..${NOCOLOUR}"
      exit 1
    fi
  else
    if [[ "$container_pulled" == false && "$ENABLE_LOGS" == true ]]; then
      echo -e "${ORANGE}EarnFM Api is not configured. Ignoring EarnFM..${NOCOLOUR}"
    fi
  fi

  # Starting Earn FM Fleetshare container
  if [[ $EARN_FM_API && "$USE_EARN_FM_FLEETSHARE" = true ]]; then
    if [ "$container_pulled" = false ]; then
      echo -e "${YELLOW}Starting EarnFM Fleetshare container..${NOCOLOUR}"
      sudo docker pull earnfm/fleetshare:latest
      if [ -f "$proxies_file" ]; then
        SOCKS_PROXIES=()
        while IFS= read -r line; do
          # Skip empty lines
          [[ -z "$line" ]] && continue
          if [[ "$line" == socks5://* ]]; then
            # Remove socks5:// prefix for config format
            proxy="${line#socks5://}"
            SOCKS_PROXIES+=("\"$proxy\"")
          fi
        done < "$proxies_file"
        if [[ ${#SOCKS_PROXIES[@]} -eq 0 ]]; then
          echo -e "${RED}Proxies file $proxies_file does not have socks5 proxies. Exiting..${NOCOLOUR}"
          exit 1
        fi
      	cat > "$earn_fm_config_file" <<-EOF
	{
	  "apiKey": "$EARN_FM_API",
	  "devices": {
	    "subnets": [],
	    "socksProxies": [$(IFS=,; echo "${SOCKS_PROXIES[*]}")]
	  },
	  "debug": false
	}
	EOF
        if [ ! -f "$earn_fm_config_file" ]; then
          echo -e "${RED}Config file could not be generated for EarnFM Fleetshare. Exiting..${NOCOLOUR}"
          exit 1
        fi
        check_container_exists earnfm$UNIQUE_ID$i earnfm/fleetshare:latest
        if CONTAINER_ID=$(sudo docker run -d $WATCH_TOWER_LABEL --name earnfm$UNIQUE_ID$i --restart=always $LOGS_PARAM $DNS_VOLUME $APPARMOR_PARAM --mount type=bind,source=$PWD/$earn_fm_config_file,target=/app/config.json earnfm/fleetshare:latest); then
          echo -e "${GREEN}Container earnfm$UNIQUE_ID$i started successfully.${NOCOLOUR}"
        else
          echo -e "${RED}Failed to start container for EarnFM. Exiting..${NOCOLOUR}"
          exit 1
        fi
      else
        echo -e "${RED}Proxies file $proxies_file does not exist. Exiting..${NOCOLOUR}"
        exit 1
      fi
    fi
  else
    if [[ "$container_pulled" == false && "$ENABLE_LOGS" == true ]]; then
      echo -e "${ORANGE}EarnFM Fleetshare is not configured. Ignoring EarnFM Fleetshare..${NOCOLOUR}"
    fi
  fi

  # Starting Traffmonetizer container
  if [[ $TRAFFMONETIZER_TOKEN ]]; then
    echo -e "${YELLOW}Starting Traffmonetizer container..${NOCOLOUR}"
    if [ "$CPU_ARCH" == "aarch64" ] || [ "$CPU_ARCH" == "arm64" ]; then
      traffmonetizer_image="traffmonetizer/cli_v2:arm64v8"
    elif [ "$CPU_ARCH" == "armv7l" ]; then
      traffmonetizer_image="traffmonetizer/cli_v2:arm32v7"
    else
      traffmonetizer_image="--platform=linux/amd64 traffmonetizer/cli_v2:latest"
    fi
    if [ "$container_pulled" = false ]; then
      sudo docker pull $traffmonetizer_image
    fi
    mkdir -p $PWD/$traffmonetizer_data_folder/data$i
    sudo chmod -R 777 $PWD/$traffmonetizer_data_folder/data$i
    traffmonetizer_env="-e HOME=/var/lib/tm"
    traffmonetizer_volume="--mount type=bind,source=$PWD/$traffmonetizer_data_folder/data$i,target=/var/lib/tm"
    check_container_exists traffmon$UNIQUE_ID$i "${traffmonetizer_image##* }"
    if CONTAINER_ID=$(sudo docker run -d $WATCH_TOWER_LABEL --name traffmon$UNIQUE_ID$i --restart=always $LOGS_PARAM $DNS_VOLUME $NETWORK_TUN $APPARMOR_PARAM $traffmonetizer_env $traffmonetizer_volume $traffmonetizer_image start accept --device-name $DEVICE_NAME$i --token $TRAFFMONETIZER_TOKEN); then
      echo -e "${GREEN}Container traffmon$UNIQUE_ID$i started successfully.${NOCOLOUR}"
    else
      echo -e "${RED}Failed to start container for Traffmonetizer. Exiting..${NOCOLOUR}"
      exit 1
    fi
  else
    if [[ "$container_pulled" == false && "$ENABLE_LOGS" == true ]]; then
      echo -e "${ORANGE}Traffmonetizer Token is not configured. Ignoring Traffmonetizer..${NOCOLOUR}"
    fi
  fi

  # Starting ProxyRack container
  if [[ $PROXYRACK_API ]]; then
    echo -e "${YELLOW}Starting Proxyrack container..${NOCOLOUR}"
    for loop_count in {1..500}; do
      if [ "$loop_count" -eq 500 ]; then
        echo -e "${RED}Unique UUID cannot be generated for ProxyRack. Exiting..${NOCOLOUR}"
        exit 1
      fi
      RANDOM_ID=`cat /dev/urandom | LC_ALL=C tr -dc 'A-F0-9' | dd bs=1 count=64 2>/dev/null`
      if [ -f $proxyrack_file ]; then
        if ! grep -qF "$RANDOM_ID" "$proxyrack_file"; then
          break
        fi
      else
        break;
      fi
    done
    if [ "$container_pulled" = false ]; then
      sudo docker pull --platform=linux/amd64 proxyrack/pop:latest
    fi
    if [ -f $proxyrack_file ] && proxyrack_uuid=$(sed "${i}q;d" $proxyrack_file);then
      if [[ $proxyrack_uuid ]];then
        echo $proxyrack_uuid
      else
        echo "Proxyrack UUID does not exist, creating UUID"
        proxyrack_uuid=$RANDOM_ID
        printf "%s\n" "$proxyrack_uuid" | tee -a $proxyrack_file
      fi
    else
      echo "Proxyrack UUID does not exist, creating UUID"
      proxyrack_uuid=$RANDOM_ID
      printf "%s\n" "$proxyrack_uuid" | tee -a $proxyrack_file
    fi

    check_container_exists proxyrack$UNIQUE_ID$i proxyrack/pop:latest
    if CONTAINER_ID=$(sudo docker run -d $WATCH_TOWER_LABEL --name proxyrack$UNIQUE_ID$i --platform=linux/amd64 $NETWORK_TUN $LOGS_PARAM $DNS_VOLUME $APPARMOR_PARAM --restart=always -e UUID=$proxyrack_uuid  -e DEVICE_NAME=$DEVICE_NAME$i -e API_KEY=$PROXYRACK_API proxyrack/pop:latest); then
      echo -e "${GREEN}Container proxyrack$UNIQUE_ID$i started successfully.${NOCOLOUR}"
    else
      echo -e "${RED}Failed to start container for Proxyrack. Exiting..${NOCOLOUR}"
      exit 1
    fi
  else
    if [[ "$container_pulled" == false && "$ENABLE_LOGS" == true ]]; then
      echo -e "${ORANGE}Proxyrack is not enabled. Ignoring Proxyrack..${NOCOLOUR}"
    fi
  fi

  # Starting ProxyBase container
  if [[ "$PROXYBASE_ACCOUNT_ID" ]]; then
    echo -e "${YELLOW}Starting Proxybase container..${NOCOLOUR}"
    if [ "$container_pulled" = false ]; then
      sudo docker pull ghcr.io/proxybaseorg/peer-cli:latest
    fi
    check_container_exists proxybase$UNIQUE_ID$i ghcr.io/proxybaseorg/peer-cli:latest
    if CONTAINER_ID=$(sudo docker run -d $WATCH_TOWER_LABEL --name proxybase$UNIQUE_ID$i $NETWORK_TUN $LOGS_PARAM $DNS_VOLUME $APPARMOR_PARAM --restart=always ghcr.io/proxybaseorg/peer-cli:latest $PROXYBASE_ACCOUNT_ID $DEVICE_NAME$i); then
      echo -e "${GREEN}Container proxybase$UNIQUE_ID$i started successfully.${NOCOLOUR}"
    else
      echo -e "${RED}Failed to start container for Proxybase. Exiting..${NOCOLOUR}"
      exit 1
    fi
  else
    if [[ "$container_pulled" == false && "$ENABLE_LOGS" == true ]]; then
      echo -e "${ORANGE}Proxybase is not enabled. Ignoring Proxybase..${NOCOLOUR}"
    fi
  fi

  # Starting ProxyBase XYZ container
  if [[ $PROXYBASEXYZ_MNEMONIC ]]; then
    if [ "$container_pulled" = false ]; then
      sudo docker pull ghcr.io/proxybasehq/proxybase-cli:latest
    fi
    if [[ "$PROXYBASEXYZ_PROXY_MODE" = true && "$container_pulled" = false ]]; then
      echo -e "${YELLOW}Starting ProxyBase XYZ container..${NOCOLOUR}"
      if [ ! -f "$proxies_file" ]; then
        echo -e "${RED}Proxies file $proxies_file does not exist. Exiting..${NOCOLOUR}"
        exit 1
      fi
      : > "$proxybasexyz_proxies_file"
      while IFS= read -r line || [[ -n "$line" ]]; do
        line=$(echo "$line" | sed 's/\r//g; s/^[[:space:]]*//; s/[[:space:]]*$//')
        [[ -z "$line" || "$line" == \#* ]] && continue
        if [[ "$line" != socks5://* ]]; then
          if [[ "$line" == *://* ]]; then proto="${line%%://*}"; else proto="(none)"; fi
          echo -e "${YELLOW}Skipping proxy with unsupported protocol '${proto}' for ProxyBase XYZ (only socks5 is supported).${NOCOLOUR}"
          continue
        fi
        echo "${line#socks5://}" >> "$proxybasexyz_proxies_file"
      done < "$proxies_file"
      if [ ! -s "$proxybasexyz_proxies_file" ]; then
        echo -e "${RED}No socks5 proxies found in $proxies_file for ProxyBase XYZ. Exiting..${NOCOLOUR}"
        exit 1
      fi
      PROXYBASEXYZ_NO_DIRECT="false"
      if [ "$USE_PROXIES" = true ]; then
        PROXYBASEXYZ_NO_DIRECT="true"
      fi
      mkdir -p "$PWD/$proxybasexyz_data_folder/data-proxy"
      sudo chmod -R 777 "$PWD/$proxybasexyz_data_folder/data-proxy"
      check_container_exists "proxybasexyz$UNIQUE_ID" ghcr.io/proxybasehq/proxybase-cli:latest
      if CONTAINER_ID=$(sudo docker run -d $WATCH_TOWER_LABEL --name "proxybasexyz$UNIQUE_ID" --restart=always $LOGS_PARAM $DNS_VOLUME $APPARMOR_PARAM -e MASTER_MNEMONIC="$PROXYBASEXYZ_MNEMONIC" -e PROXYBASE_HD_INDEX=0 -e PROXYBASE_NO_DIRECT="$PROXYBASEXYZ_NO_DIRECT" -e PROXYBASE_DIR=/data/proxybase --mount "type=bind,source=$PWD/$proxybasexyz_data_folder/data-proxy,target=/data/proxybase" --mount "type=bind,source=$PWD/$proxybasexyz_proxies_file,target=/proxies.txt,readonly" ghcr.io/proxybasehq/proxybase-cli:latest proxybase-cli seller start --upstream-file /proxies.txt); then
        echo -e "${GREEN}Container proxybasexyz$UNIQUE_ID started successfully.${NOCOLOUR}"
      else
        echo -e "${RED}Failed to start container for ProxyBase XYZ. Exiting..${NOCOLOUR}"
        exit 1
      fi
    elif [ "$PROXYBASEXYZ_PROXY_MODE" != true ]; then
      echo -e "${YELLOW}Starting ProxyBase XYZ container..${NOCOLOUR}"
      mkdir -p "$PWD/$proxybasexyz_data_folder/data$i"
      sudo chmod -R 777 "$PWD/$proxybasexyz_data_folder/data$i"
      check_container_exists "proxybasexyz$UNIQUE_ID$i" ghcr.io/proxybasehq/proxybase-cli:latest
      if CONTAINER_ID=$(sudo docker run -d $WATCH_TOWER_LABEL --name "proxybasexyz$UNIQUE_ID$i" --restart=always $LOGS_PARAM $DNS_VOLUME $NETWORK_TUN $APPARMOR_PARAM -e MASTER_MNEMONIC="$PROXYBASEXYZ_MNEMONIC" -e PROXYBASE_HD_INDEX=0 -e PROXYBASE_NO_DIRECT=false -e PROXYBASE_DIR=/data/proxybase --mount "type=bind,source=$PWD/$proxybasexyz_data_folder/data$i,target=/data/proxybase" ghcr.io/proxybasehq/proxybase-cli:latest); then
        echo -e "${GREEN}Container proxybasexyz$UNIQUE_ID$i started successfully.${NOCOLOUR}"
      else
        echo -e "${RED}Failed to start container for ProxyBase XYZ. Exiting..${NOCOLOUR}"
        exit 1
      fi
    fi
  else
    if [[ "$container_pulled" == false && "$ENABLE_LOGS" == true ]]; then
      echo -e "${ORANGE}ProxyBase XYZ mnemonic is not configured. Ignoring ProxyBase XYZ..${NOCOLOUR}"
    fi
  fi

  # Starting IPRoyals pawns container
  if [[ $IPROYALS_EMAIL && $IPROYALS_PASSWORD ]]; then
    echo -e "${YELLOW}Starting IPRoyals container..${NOCOLOUR}"
    if [ "$container_pulled" = false ]; then
      sudo docker pull iproyal/pawns-cli:latest
    fi
    check_container_exists pawns$UNIQUE_ID$i iproyal/pawns-cli:latest
    if CONTAINER_ID=$(sudo docker run -d $WATCH_TOWER_LABEL --name pawns$UNIQUE_ID$i --restart=on-failure:5 $LOGS_PARAM $DNS_VOLUME $NETWORK_TUN $APPARMOR_PARAM iproyal/pawns-cli:latest -email=$IPROYALS_EMAIL -password=$IPROYALS_PASSWORD -device-name=$DEVICE_NAME$i -device-id=$DEVICE_NAME$i -accept-tos); then
      echo -e "${GREEN}Container pawns$UNIQUE_ID$i started successfully.${NOCOLOUR}"
    else
      echo -e "${RED}Failed to start container for IPRoyals. Exiting..${NOCOLOUR}"
      exit 1
    fi
  else
    if [[ "$container_pulled" == false && "$ENABLE_LOGS" == true ]]; then
      echo -e "${ORANGE}IPRoyals Email or Password is not configured. Ignoring IPRoyals..${NOCOLOUR}"
    fi
  fi

  # Starting Wipter container
  if [[ $WIPTER_EMAIL && $WIPTER_PASSWORD ]]; then
    echo -e "${YELLOW}Starting Wipter container..${NOCOLOUR}"
    if [ "$container_pulled" = false ]; then
      sudo docker pull ghcr.io/techroy23/docker-wipter:latest
    fi
    local wipter_hostname_args=()
    if [[ -z "$NETWORK_TUN" ]]; then
      wipter_hostname_args=(--hostname "$DEVICE_NAME")
    fi
    check_container_exists wipter$UNIQUE_ID$i ghcr.io/techroy23/docker-wipter:latest
    if CONTAINER_ID=$(sudo docker run -d $WATCH_TOWER_LABEL --name wipter$UNIQUE_ID$i "${wipter_hostname_args[@]}" --memory="$WIPTER_MEMORY_LIMIT" --cpus="$WIPTER_CPU_LIMIT" --restart=always $LOGS_PARAM $DNS_VOLUME $NETWORK_TUN $APPARMOR_PARAM -e WIPTER_EMAIL=$WIPTER_EMAIL -e WIPTER_PASSWORD=$WIPTER_PASSWORD ghcr.io/techroy23/docker-wipter:latest); then
      echo -e "${GREEN}Container wipter$UNIQUE_ID$i started successfully.${NOCOLOUR}"
    else
      echo -e "${RED}Failed to start container for Wipter. Exiting..${NOCOLOUR}"
      exit 1
    fi
  else
    if [[ "$container_pulled" == false && "$ENABLE_LOGS" == true ]]; then
      echo -e "${ORANGE}Wipter Email or Password is not configured. Ignoring Wipter..${NOCOLOUR}"
    fi
  fi

  # Starting PacketShare container
  if [[ $PACKETSHARE_EMAIL && $PACKETSHARE_PASSWORD ]]; then
    echo -e "${YELLOW}Starting PacketShare container..${NOCOLOUR}"
    if [ "$container_pulled" = false ]; then
      sudo docker pull packetshare/packetshare:latest
    fi
    check_container_exists packetshare$UNIQUE_ID$i packetshare/packetshare:latest
    if CONTAINER_ID=$(sudo docker run -d $WATCH_TOWER_LABEL --name packetshare$UNIQUE_ID$i --restart=always $LOGS_PARAM $DNS_VOLUME $NETWORK_TUN $APPARMOR_PARAM packetshare/packetshare:latest -accept-tos -email=$PACKETSHARE_EMAIL -password=$PACKETSHARE_PASSWORD); then
      echo -e "${GREEN}Container packetshare$UNIQUE_ID$i started successfully.${NOCOLOUR}"
    else
      echo -e "${RED}Failed to start container for PacketShare. Exiting..${NOCOLOUR}"
      exit 1
    fi
  else
    if [[ "$container_pulled" == false && "$ENABLE_LOGS" == true ]]; then
      echo -e "${ORANGE}PacketShare Email or Password is not configured. Ignoring PacketShare..${NOCOLOUR}"
    fi
  fi

  # Starting Peer2Profit container
  if [[ $PEER2PROFIT_EMAIL ]]; then
    echo -e "${YELLOW}Starting Peer2Profit container..${NOCOLOUR}"
    if [ "$container_pulled" = false ]; then
      sudo docker pull --platform=linux/amd64 enwaiax/peer2profit:latest
    fi
    check_container_exists peer2profit$UNIQUE_ID$i enwaiax/peer2profit:latest
    if CONTAINER_ID=$(sudo docker run -d $WATCH_TOWER_LABEL --platform=linux/amd64 --name peer2profit$UNIQUE_ID$i $NETWORK_TUN $LOGS_PARAM $DNS_VOLUME $APPARMOR_PARAM --restart always -e email=$PEER2PROFIT_EMAIL enwaiax/peer2profit:latest); then
      echo -e "${GREEN}Container peer2profit$UNIQUE_ID$i started successfully.${NOCOLOUR}"
    else
      echo -e "${RED}Failed to start container for Peer2Profit. Exiting..${NOCOLOUR}"
      exit 1
    fi
  else
    if [[ "$container_pulled" == false && "$ENABLE_LOGS" == true ]]; then
      echo -e "${ORANGE}Peer2Profit Email is not configured. Ignoring Peer2Profit..${NOCOLOUR}"
    fi
  fi

  # Starting AntGain container
  if [[ $ANTGAIN_API_KEY ]]; then
    echo -e "${YELLOW}Starting AntGain container..${NOCOLOUR}"
    if [ "$container_pulled" = false ]; then
      if ! command -v uuidgen &> /dev/null; then
        echo -e "${RED}uuidgen is not installed. Attempting to install it...${NOCOLOUR}"
        sudo apt-get update && sudo apt-get -y install uuid-runtime          
      fi
      sudo docker pull pinors/antgain-cli:latest
    fi
    for loop_count in {1..500}; do
      if [ "$loop_count" -eq 500 ]; then
        echo -e "${RED}Unique UUID cannot be generated for AntGain. Exiting..${NOCOLOUR}"
        exit 1
      fi
      RANDOM_ID=$(uuidgen | tr '[:upper:]' '[:lower:]')
      if [ -f $antgain_file ]; then
        if ! grep -qF "$RANDOM_ID" "$antgain_file"; then
          break
        fi
      else
        break;
      fi
    done
    if [[ ! $RANDOM_ID ]]; then
      echo -e "${RED}Unable to install uuidgen automatically. Please install it manually and try again. Exiting...${NOCOLOUR}"
      exit 1;                                                                   
    fi
    if [ -f $antgain_file ] && antgain_uuid=$(sed "${i}q;d" $antgain_file);then
      if [[ $antgain_uuid ]];then
        echo $antgain_uuid
      else
        echo "Antgain UUID does not exist, creating UUID"
        antgain_uuid=$RANDOM_ID
        printf "%s\n" "$antgain_uuid" | tee -a $antgain_file
      fi
    else
      echo "Antgain UUID does not exist, creating UUID"
      antgain_uuid=$RANDOM_ID
      printf "%s\n" "$antgain_uuid" | tee -a $antgain_file
    fi

    check_container_exists antgain$UNIQUE_ID$i pinors/antgain-cli:latest
    if CONTAINER_ID=$(sudo docker run -d $WATCH_TOWER_LABEL --name antgain$UNIQUE_ID$i $NETWORK_TUN $LOGS_PARAM $DNS_VOLUME $APPARMOR_PARAM --restart always -e ANTGAIN_API_KEY=$ANTGAIN_API_KEY -e ANTGAIN_DEVICE_ID=$antgain_uuid --no-healthcheck pinors/antgain-cli:latest run); then
      echo -e "${GREEN}Container antgain$UNIQUE_ID$i started successfully.${NOCOLOUR}"
    else
      echo -e "${RED}Failed to start container for AntGain. Exiting..${NOCOLOUR}"
      exit 1
    fi
  else
    if [[ "$container_pulled" == false && "$ENABLE_LOGS" == true ]]; then
      echo -e "${ORANGE}AntGain API is not configured. Ignoring AntGain..${NOCOLOUR}"
    fi
  fi

  # Starting WizardGain container
  if [[ $WIZARD_GAIN_EMAIL ]]; then
    echo -e "${YELLOW}Starting WizardGain container..${NOCOLOUR}"
    if [ "$container_pulled" = false ]; then
      sudo docker pull wizardgain/worker:latest
    fi
    check_container_exists wizardgain$UNIQUE_ID$i wizardgain/worker:latest
    if CONTAINER_ID=$(sudo docker run -d $WATCH_TOWER_LABEL --name wizardgain$UNIQUE_ID$i $NETWORK_TUN $LOGS_PARAM $DNS_VOLUME $APPARMOR_PARAM --restart always -e EMAIL=$WIZARD_GAIN_EMAIL wizardgain/worker:latest); then
      echo -e "${GREEN}Container wizardgain$UNIQUE_ID$i started successfully.${NOCOLOUR}"
    else
      echo -e "${RED}Failed to start container for WizardGain. Exiting..${NOCOLOUR}"
      exit 1
    fi
  else
    if [[ "$container_pulled" == false && "$ENABLE_LOGS" == true ]]; then
      echo -e "${ORANGE}WizardGain Email is not configured. Ignoring WizardGain..${NOCOLOUR}"
    fi
  fi

  # Starting PacketStream container
  if [[ $PACKETSTREAM_CID ]]; then
    echo -e "${YELLOW}Starting PacketStream container..${NOCOLOUR}"
    if [ "$container_pulled" = false ]; then
      sudo docker pull packetstream/psclient:latest
    fi
    check_container_exists packetstream$UNIQUE_ID$i packetstream/psclient:latest
    if CONTAINER_ID=$(sudo docker run -d $WATCH_TOWER_LABEL --name packetstream$UNIQUE_ID$i $NETWORK_TUN $LOGS_PARAM $DNS_VOLUME $APPARMOR_PARAM --restart always -e HTTP_PROXY="" -e HTTPS_PROXY="" -e CID=$PACKETSTREAM_CID packetstream/psclient:latest); then
      echo -e "${GREEN}Container packetstream$UNIQUE_ID$i started successfully.${NOCOLOUR}"
    else
      echo -e "${RED}Failed to start container for PacketStream. Exiting..${NOCOLOUR}"
      exit 1
    fi
  else
    if [[ "$container_pulled" == false && "$ENABLE_LOGS" == true ]]; then
      echo -e "${ORANGE}PacketStream CID is not configured. Ignoring PacketStream..${NOCOLOUR}"
    fi
  fi

  # Starting Proxylite container
  if [[ $PROXYLITE_USER_ID ]]; then
    echo -e "${YELLOW}Starting Proxylite container..${NOCOLOUR}"
    if [ "$container_pulled" = false ]; then
      sudo docker pull proxylite/proxyservice:latest
      check_container_exists dindproxylite$UNIQUE_ID$i
      if CONTAINER_ID=$(sudo docker run -d --name dindproxylite$UNIQUE_ID$i $LOGS_PARAM $DNS_VOLUME $APPARMOR_PARAM --restart=always --mount type=bind,source=/var/run/docker.sock,target=/var/run/docker.sock --mount type=bind,source=$(which docker),target=/usr/bin/docker --mount type=bind,source=$PWD,target=/proxylite --network none docker:cli /bin/sh -c 'cd /proxylite && chmod +x /proxylite/restart.sh && while true; do sleep 86400; /proxylite/restart.sh --restartProxylite; done'); then
         echo -e "${GREEN}Container dindproxylite$UNIQUE_ID$i started successfully.${NOCOLOUR}"
      else
        echo -e "${RED}Failed to start container for Proxylite restart. Exiting..${NOCOLOUR}"
        exit 1
      fi
    fi
    check_container_exists proxylite$UNIQUE_ID$i proxylite/proxyservice:latest
    if CONTAINER_ID=$(sudo docker run -d $WATCH_TOWER_LABEL --name proxylite$UNIQUE_ID$i $NETWORK_TUN $LOGS_PARAM $DNS_VOLUME $APPARMOR_PARAM -e USER_ID=$PROXYLITE_USER_ID --restart=always proxylite/proxyservice:latest); then
      echo -e "${GREEN}Container proxylite$UNIQUE_ID$i started successfully.${NOCOLOUR}"
    else
      echo -e "${RED}Failed to start container for Proxylite. Exiting..${NOCOLOUR}"
      exit 1
    fi
  else
    if [[ "$container_pulled" == false && "$ENABLE_LOGS" == true ]]; then
      echo -e "${ORANGE}Proxylite is not configured. Ignoring Proxylite..${NOCOLOUR}"
    fi
  fi

  # Starting URnetwork container (meso-miner)
  if [[ $UR_AUTH_TOKEN ]]; then
    if [ "$container_pulled" = false ]; then
      sudo docker pull ghcr.io/urfoundation/meso-miner:latest
      # Create the default URnetwork folder that holds the master JWT
      mkdir -p $PWD/$urnetwork_data_folder/data/.urnetwork
      sudo chmod -R 777 $PWD/$urnetwork_data_folder/data/.urnetwork
      # Obtain the JWT once via the official URnetwork API and store it in the default folder
      if [ ! -f "$PWD/$urnetwork_data_folder/data/.urnetwork/jwt" ]; then
        echo -e "${YELLOW}Authenticating with URnetwork API..${NOCOLOUR}"
        API_RESPONSE=$(sudo docker run --rm $DNS_VOLUME $APPARMOR_PARAM docker:cli sh -c "wget -qO- --header='Content-Type: application/json' --post-data='{\"auth_code\": \"$UR_AUTH_TOKEN\"}' https://api.bringyour.com/auth/code-login")
        if command -v jq >/dev/null 2>&1; then
          UR_JWT=$(echo "$API_RESPONSE" | jq -r '.by_jwt // empty')
        else
          UR_JWT=$(echo "$API_RESPONSE" | sed -n 's/.*"by_jwt"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
        fi
        if [[ -z "$UR_JWT" || "$UR_JWT" == "null" ]]; then
          echo -e "${RED}Failed to obtain JWT from URnetwork API. Response: $API_RESPONSE${NOCOLOUR}"
          echo -e "${RED}JWT file could not be generated for URnetwork. Exiting..${NOCOLOUR}"
          exit 1
        fi
        echo -n "$UR_JWT" > "$PWD/$urnetwork_data_folder/data/.urnetwork/jwt"
        echo -e "${GREEN}JWT written to $PWD/$urnetwork_data_folder/data/.urnetwork/jwt${NOCOLOUR}"
      fi
      if [ "$UR_NETWORK_PROXY_MODE" = true ]; then
        echo -e "${YELLOW}Starting URnetwork container..${NOCOLOUR}"
        if [ -f "$proxies_file" ]; then
          SOCKS_PROXIES=()
          while IFS= read -r line; do
            # Skip empty lines
            [[ -z "$line" ]] && continue
            if [[ "$line" == socks5://* ]]; then
              SOCKS_PROXY=$line
              SOCKS_NO_SCHEME="${SOCKS_PROXY#socks5://}"
              if [[ "$SOCKS_NO_SCHEME" == *@* ]]; then
                SOCKS_CREDS="${SOCKS_NO_SCHEME%@*}"
                SOCKS_HOSTPORT="${SOCKS_NO_SCHEME##*@}"
                SOCKS_USER="${SOCKS_CREDS%%:*}"
                SOCKS_PASS="${SOCKS_CREDS#*:}"
              else
                SOCKS_HOSTPORT="$SOCKS_NO_SCHEME"
                SOCKS_USER=""
                SOCKS_PASS=""
              fi
              SOCKS_ADDR="${SOCKS_HOSTPORT%%:*}"
              SOCKS_PORT="${SOCKS_HOSTPORT##*:}"
              if [[ $SOCKS_USER && $SOCKS_PASS ]]; then
                echo "$SOCKS_ADDR:$SOCKS_PORT:$SOCKS_USER:$SOCKS_PASS" >> $ur_proxies_file
              else
                echo "$SOCKS_ADDR:$SOCKS_PORT" >> $ur_proxies_file
              fi
            fi
          done < "$proxies_file"
        fi
        if [ ! -f "$ur_proxies_file" ]; then
          echo -e "${RED}Proxies file $ur_proxies_file does not have socks5 proxies. Exiting..${NOCOLOUR}"
          exit 1
        fi
        # Create the shared proxy data folder and copy the JWT only if it does not already exist
        mkdir -p $PWD/$urnetwork_data_folder/data-proxy/.urnetwork
        sudo chmod -R 777 $PWD/$urnetwork_data_folder/data-proxy/.urnetwork
        if [ ! -f "$PWD/$urnetwork_data_folder/data-proxy/.urnetwork/jwt" ]; then
          cp $PWD/$urnetwork_data_folder/data/.urnetwork/jwt $PWD/$urnetwork_data_folder/data-proxy/.urnetwork/jwt
          echo -e "${GREEN}JWT copied to $PWD/$urnetwork_data_folder/data-proxy/.urnetwork/jwt${NOCOLOUR}"
        else
          echo -e "${YELLOW}JWT already exists in $PWD/$urnetwork_data_folder/data-proxy/.urnetwork. Skipping copy..${NOCOLOUR}"
        fi
        check_container_exists urnetwork$UNIQUE_ID$i ghcr.io/urfoundation/meso-miner:latest
        if CONTAINER_ID=$(sudo docker run -d $WATCH_TOWER_LABEL --name urnetwork$UNIQUE_ID$i --restart=always $LOGS_PARAM $DNS_VOLUME $APPARMOR_PARAM --cap-add=NET_ADMIN --cap-add=NET_RAW --sysctl net.ipv4.ip_forward=1 -e AUTH=authcode -e URNETWORK_PROFILE=auto -e URNETWORK_RAMLOGS=1 -e HOST_HOSTNAME="$DEVICE_NAME$i" --mount type=bind,source="$PWD/$urnetwork_data_folder/data-proxy/.urnetwork",target=/root/.urnetwork --mount type=bind,source="$PWD/$ur_proxies_file",target=/app/proxy.txt ghcr.io/urfoundation/meso-miner:latest); then
          echo -e "${GREEN}Container urnetwork$UNIQUE_ID$i started successfully.${NOCOLOUR}"
        else
          echo -e "${RED}Failed to start container for URnetwork. Exiting..${NOCOLOUR}"
          exit 1
        fi
      fi
    fi
    if [ "$UR_NETWORK_PROXY_MODE" != true ]; then
      echo -e "${YELLOW}Starting URnetwork container..${NOCOLOUR}"
      # Per-instance data folder with its own copy of the JWT
      mkdir -p $PWD/$urnetwork_data_folder/data$i/.urnetwork
      sudo chmod -R 777 $PWD/$urnetwork_data_folder/data$i/.urnetwork
      if [ ! -f "$PWD/$urnetwork_data_folder/data$i/.urnetwork/jwt" ]; then
        cp $PWD/$urnetwork_data_folder/data/.urnetwork/jwt $PWD/$urnetwork_data_folder/data$i/.urnetwork/jwt
        echo -e "${GREEN}JWT copied to $PWD/$urnetwork_data_folder/data$i/.urnetwork/jwt${NOCOLOUR}"
      else
        echo -e "${YELLOW}JWT already exists in $PWD/$urnetwork_data_folder/data$i/.urnetwork. Skipping copy..${NOCOLOUR}"
      fi
      local ur_sysctl_args=()
      if [[ -z "$NETWORK_TUN" ]]; then
        ur_sysctl_args=(--sysctl net.ipv4.ip_forward=1)
      fi
      check_container_exists urnetwork$UNIQUE_ID$i ghcr.io/urfoundation/meso-miner:latest
      if CONTAINER_ID=$(sudo docker run -d $WATCH_TOWER_LABEL --name urnetwork$UNIQUE_ID$i --restart=always $NETWORK_TUN $LOGS_PARAM $DNS_VOLUME $APPARMOR_PARAM --cap-add=NET_ADMIN --cap-add=NET_RAW "${ur_sysctl_args[@]}" -e AUTH=authcode -e URNETWORK_PROFILE=auto -e URNETWORK_RAMLOGS=1 -e HOST_HOSTNAME="$DEVICE_NAME$i" --mount type=bind,source="$PWD/$urnetwork_data_folder/data$i/.urnetwork",target=/root/.urnetwork ghcr.io/urfoundation/meso-miner:latest); then
        echo -e "${GREEN}Container urnetwork$UNIQUE_ID$i started successfully.${NOCOLOUR}"
      else
        echo -e "${RED}Failed to start container for URnetwork. Exiting..${NOCOLOUR}"
        exit 1
      fi
    fi
  else
    if [[ "$container_pulled" == false && "$ENABLE_LOGS" == true ]]; then
      echo -e "${ORANGE}URnetwork Node is not enabled. Ignoring URnetwork..${NOCOLOUR}"
    fi
  fi

  # Starting Titan Network container
  if [[ $TITAN_HASH ]]; then
    if [ "$container_pulled" = false ]; then
      sudo docker pull nezha123/titan-edge:latest
      mkdir -p $PWD/$titan_data_folder/data$i
      sudo chmod -R 777 $PWD/$titan_data_folder/data$i
      titan_volume="--mount type=bind,source=$PWD/$titan_data_folder/data$i,target=/root/.titanedge"
      check_container_exists titan$UNIQUE_ID$i nezha123/titan-edge:latest
      if CONTAINER_ID=$(sudo  docker run -d $WATCH_TOWER_LABEL --name titan$UNIQUE_ID$i --restart=always $LOGS_PARAM $DNS_VOLUME $NETWORK_TUN $APPARMOR_PARAM $titan_volume nezha123/titan-edge:latest); then
        echo -e "${GREEN}Container titan$UNIQUE_ID$i started successfully.${NOCOLOUR}"
      else
        echo -e "${RED}Failed to start container for Titan Network. Exiting..${NOCOLOUR}"
        exit 1
      fi
      sleep 5
      sudo docker run --rm -it $APPARMOR_PARAM $titan_volume nezha123/titan-edge:latest bind --hash=$TITAN_HASH https://api-test1.container1.titannet.io/api/v2/device/binding
      echo -e "${GREEN}The current script is designed to support only a single device for the Titan Network. Please create a new folder, download the InternetIncome script, and add the appropriate hash for the new device.${NOCOLOUR}"
    fi
  else
    if [[ "$container_pulled" == false && "$ENABLE_LOGS" == true ]]; then
      echo -e "${ORANGE}Titan Network Hash is not configured. Ignoring Titan Network..${NOCOLOUR}"
    fi
  fi

  # Starting IdlePay container (native proxy list, one persistent device per folder)
  if [[ $IDLEPAY_KEY || -f "$PWD/$idlepay_data_folder/data/config.json" ]]; then
    if [ "$container_pulled" = false ]; then
      echo -e "${YELLOW}Starting IdlePay container..${NOCOLOUR}"
      local idlepay_direct=on
      local idlepay_proxy_volume=()
      if [ "$USE_PROXIES" = true ]; then
        if grep -Ev '^[[:space:]]*(#|$|(socks5|socks5h|http|https)://)' "$proxies_file" | grep -q .; then
          echo -e "${RED}IdlePay supports only static HTTP/HTTPS/SOCKS5 proxies. Disable IdlePay or use supported proxies. Exiting..${NOCOLOUR}"
          exit 1
        fi
        : > "$idlepay_proxies_file"
        while IFS= read -r ip_line || [[ -n "$ip_line" ]]; do
          ip_line=$(echo "$ip_line" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
          [[ -z "$ip_line" || "$ip_line" == \#* ]] && continue
          local ip_rest="${ip_line#*://}"
          local ip_hostport ip_user ip_pass
          if [[ "$ip_rest" == *@* ]]; then
            local ip_creds="${ip_rest%@*}"
            ip_hostport="${ip_rest##*@}"
            ip_user="${ip_creds%%:*}"
            ip_pass="${ip_creds#*:}"
            echo "${ip_hostport}:${ip_user}:${ip_pass}" >> "$idlepay_proxies_file"
          else
            ip_hostport="$ip_rest"
            echo "${ip_hostport}" >> "$idlepay_proxies_file"
          fi
        done < "$proxies_file"
        if [ ! -s "$idlepay_proxies_file" ]; then
          echo -e "${RED}Proxies file $idlepay_proxies_file could not be generated for IdlePay. Exiting..${NOCOLOUR}"
          exit 1
        fi
        idlepay_direct=off
        idlepay_proxy_volume=(--mount "type=bind,source=$PWD/$idlepay_proxies_file,target=/proxies.txt,readonly")
      fi
      sudo docker pull ghcr.io/idlepay/idlepay:latest
      mkdir -p "$PWD/$idlepay_data_folder/data"
      check_container_exists idlepay$UNIQUE_ID ghcr.io/idlepay/idlepay:latest
      if CONTAINER_ID=$(sudo docker run -d $WATCH_TOWER_LABEL --name idlepay$UNIQUE_ID --restart unless-stopped --hostname "$DEVICE_NAME" $LOGS_PARAM $DNS_VOLUME $APPARMOR_PARAM -e IDLEPAY_KEY="$IDLEPAY_KEY" -e IDLEPAY_DIRECT="$idlepay_direct" --mount "type=bind,source=$PWD/$idlepay_data_folder/data,target=/etc/idlepay" "${idlepay_proxy_volume[@]}" ghcr.io/idlepay/idlepay:latest); then
        echo -e "${GREEN}Container idlepay$UNIQUE_ID started successfully. Check enrollment with: sudo docker exec idlepay$UNIQUE_ID idlepay status${NOCOLOUR}"
      else
        echo -e "${RED}Failed to start container for IdlePay. Exiting..${NOCOLOUR}"
        exit 1
      fi
    fi
  else
    if [[ "$container_pulled" == false && "$ENABLE_LOGS" == true ]]; then
      echo -e "${ORANGE}IdlePay enrollment key is not configured. Ignoring IdlePay..${NOCOLOUR}"
    fi
  fi

  # Starting Trees native client (one container per proxy when USE_PROXIES=true, or direct once).
  # Each node keeps its own persistent state in trees-data/ (or trees-data/data$i/).
  if [[ "$TREES_ENABLED" == true ]]; then
    local trees_image="treesctl-native:latest"
    local trees_archive="$PWD/treesctl-native.tar"
    local trees_data_dir="$PWD/trees-data"
    if [[ -n "$i" ]]; then
      trees_data_dir="$PWD/trees-data/data$i"
    fi
    local trees_cookies_file="${TREES_COOKIES_FILE:-trees-cookies.txt}"
    if [[ "$trees_cookies_file" != /* ]]; then
      trees_cookies_file="$PWD/$trees_cookies_file"
    fi
    if [ ! -f "$trees_cookies_file" ] && [ -f "$PWD/trees_cookies.json" ]; then
      trees_cookies_file="$PWD/trees_cookies.json"
    fi
    echo -e "${YELLOW}Starting Trees native client container..${NOCOLOUR}"
    if [ "$container_pulled" = false ]; then
      if ! sudo docker image inspect "$trees_image" >/dev/null 2>&1; then
        if [ -f "$trees_archive" ]; then
          echo -e "${YELLOW}Loading Trees image archive..${NOCOLOUR}"
          sudo docker load -i "$trees_archive"
        elif [ -f "$PWD/treesctl/Dockerfile.native" ]; then
          echo -e "${YELLOW}Building Trees native image from treesctl/..${NOCOLOUR}"
          sudo docker build -f "$PWD/treesctl/Dockerfile.native" -t "$trees_image" "$PWD/treesctl"
        else
          echo -e "${RED}Trees image $trees_image is not loaded and neither $trees_archive nor treesctl/Dockerfile.native was found. Exiting..${NOCOLOUR}"
          exit 1
        fi
      fi
    fi
    mkdir -p "$trees_data_dir"
    if [ ! -f "$trees_data_dir/state.json" ] || ! grep -q '"refresh_token"[[:space:]]*:[[:space:]]*"[^"]\+"' "$trees_data_dir/state.json" 2>/dev/null; then
      if [ -f "$trees_cookies_file" ]; then
        echo -e "${YELLOW}No Trees login found in $trees_data_dir; authenticating via $trees_cookies_file..${NOCOLOUR}"
        local trees_exchange_code=""
        if ! trees_exchange_code=$(python3 - "$trees_cookies_file" <<'PYEOF'
import http.cookiejar
import json
import sys
import urllib.error
import urllib.request
from urllib.parse import parse_qs, urlparse

class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None

cj = http.cookiejar.CookieJar()
with open(sys.argv[1], "r", encoding="utf-8") as f:
    raw = f.read().strip()

def add_cookie(domain, name, value, path="/"):
    cj.set_cookie(http.cookiejar.Cookie(
        version=0, name=name, value=value,
        port=None, port_specified=False,
        domain=domain, domain_specified=True,
        domain_initial_dot=domain.startswith("."),
        path=path, path_specified=True,
        secure=True, expires=None, discard=True,
        comment=None, comment_url=None, rest={}, rfc2109=False
    ))

if raw.startswith("[") or raw.startswith("{"):
    data = json.loads(raw)
    if isinstance(data, dict):
        data = data.get("cookies", [])
    for c in data:
        domain = c.get("domain", "")
        if domain and c.get("name"):
            add_cookie(domain, c["name"], c.get("value", ""), c.get("path", "/"))
elif "\t" in raw:
    for line in raw.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) >= 7:
            add_cookie(parts[0], parts[5], parts[6], parts[2] or "/")
else:
    for part in raw.split(";"):
        if "=" in part:
            k, v = part.strip().split("=", 1)
            add_cookie("auth.trees.app", k.strip(), v.strip())
            add_cookie(".trees.app", k.strip(), v.strip())

opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(cj), NoRedirect())
opener.addheaders = [("User-Agent", "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")]

url = "https://api.trees.app/api/v1/accounts/login?client_type=desktop&redirect_uri=trees%3A%2F%2Fauth%2Fcallback"
for _ in range(12):
    req = urllib.request.Request(url, method="GET")
    try:
        resp = opener.open(req, timeout=20)
        headers = resp.headers
    except urllib.error.HTTPError as e:
        headers = e.headers
    loc = headers.get("Location")
    if not loc:
        sys.stderr.write(f"Trees cookie auth stopped without redirect at {url}\n")
        sys.exit(1)
    if "/accounts/auth-success/" in loc and "exchange=" in loc:
        qs = parse_qs(urlparse(loc).query)
        code = qs.get("exchange", [""])[0]
        if code:
            print(code)
            sys.exit(0)
    if loc.startswith("trees://"):
        qs = parse_qs(urlparse(loc).query)
        code = qs.get("code", [""])[0]
        if code:
            print(code)
            sys.exit(0)
    if loc.startswith("/"):
        p = urlparse(url)
        url = f"{p.scheme}://{p.netloc}{loc}"
    else:
        url = loc

sys.stderr.write("Trees cookie auth exceeded max redirects\n")
sys.exit(1)
PYEOF
); then
          echo -e "${RED}Trees cookie authentication failed. Refresh $trees_cookies_file or log in manually. Exiting..${NOCOLOUR}"
          exit 1
        fi
        if ! sudo docker run --rm $LOGS_PARAM $DNS_VOLUME $APPARMOR_PARAM --mount "type=bind,source=$trees_data_dir,target=/data" "$trees_image" login "$trees_exchange_code"; then
          echo -e "${RED}Trees token exchange failed for $trees_data_dir. Exiting..${NOCOLOUR}"
          exit 1
        fi
        sleep 1
      else
        echo -e "${RED}Trees is not logged in in $trees_data_dir and $trees_cookies_file was not found. Export cookies or run manual login first. Exiting..${NOCOLOUR}"
        exit 1
      fi
    fi
    local trees_device_index="${i:-1}"
    local trees_device_name="${DEVICE_NAME}${trees_device_index}"
    if grep -q '"device_id"[[:space:]]*:[[:space:]]*"[^"]\+"' "$trees_data_dir/state.json" 2>/dev/null && grep -q '"sdk_token"[[:space:]]*:[[:space:]]*"[^"]\+"' "$trees_data_dir/state.json" 2>/dev/null; then
      echo -e "${GREEN}Reusing saved Trees device identity in $trees_data_dir.${NOCOLOUR}"
    elif ! sudo docker run --rm $LOGS_PARAM $DNS_VOLUME $APPARMOR_PARAM --mount "type=bind,source=$trees_data_dir,target=/data" "$trees_image" register "$trees_device_name"; then
      echo -e "${RED}Trees registration failed for $trees_device_name. Exiting..${NOCOLOUR}"
      exit 1
    fi
    check_container_exists "trees$UNIQUE_ID$i" "$trees_image"
    # This locally supplied image is not managed by Watchtower.
    WATCH_TOWER_LABEL=""
    if CONTAINER_ID=$(sudo docker run -d --name "trees$UNIQUE_ID$i" --restart=always $NETWORK_TUN $LOGS_PARAM $DNS_VOLUME $APPARMOR_PARAM --mount "type=bind,source=$trees_data_dir,target=/data" "$trees_image" run-native); then
      echo -e "${GREEN}Container trees$UNIQUE_ID$i started successfully.${NOCOLOUR}"
    else
      echo -e "${RED}Failed to start the Trees native client container. Exiting..${NOCOLOUR}"
      exit 1
    fi
  fi

  # Starting Bandwidth Sharing container
  if [[ ( $BANDWIDTH_SHARING_EMAIL && $BANDWIDTH_SHARING_PASSWORD ) || -f "$PWD/$bandwidth_sharing_data_folder/com.bandwidth-app.desktop/device.json" ]]; then
    local bs_arch
    bs_arch=$(uname -m)
    if [[ "$bs_arch" != "x86_64" ]]; then
      echo -e "${RED}Bandwidth Sharing only provides an x86_64 Linux client (detected $bs_arch). Ignoring Bandwidth Sharing..${NOCOLOUR}"
    else
      local bs_image="bandwidth-sharing:latest"
      local bs_data_dir="$PWD/$bandwidth_sharing_data_folder"
      if [[ -n "$i" ]]; then
        bs_data_dir="$PWD/$bandwidth_sharing_data_folder/data$i"
      fi
      echo -e "${YELLOW}Starting Bandwidth Sharing container..${NOCOLOUR}"
      if [ "$container_pulled" = false ]; then
        if ! sudo docker image inspect "$bs_image" >/dev/null 2>&1; then
          if [ -f "$PWD/bandwidth-sharing/Dockerfile" ]; then
            echo -e "${YELLOW}Building Bandwidth Sharing image from bandwidth-sharing/..${NOCOLOUR}"
            sudo docker build -f "$PWD/bandwidth-sharing/Dockerfile" -t "$bs_image" "$PWD/bandwidth-sharing"
          else
            echo -e "${RED}Bandwidth Sharing image $bs_image is not loaded and bandwidth-sharing/Dockerfile was not found. Exiting..${NOCOLOUR}"
            exit 1
          fi
        fi
      fi
      mkdir -p "$bs_data_dir"
      check_container_exists "bandwidthsharing$UNIQUE_ID$i" "$bs_image"
      # This locally built image is not managed by Watchtower.
      WATCH_TOWER_LABEL=""
      local bs_device_name="${DEVICE_NAME}${i}"
      if CONTAINER_ID=$(sudo docker run -d --name "bandwidthsharing$UNIQUE_ID$i" --restart=always $NETWORK_TUN $LOGS_PARAM $DNS_VOLUME $APPARMOR_PARAM --mount "type=bind,source=$bs_data_dir,target=/data" -e BANDWIDTH_SHARING_EMAIL="$BANDWIDTH_SHARING_EMAIL" -e BANDWIDTH_SHARING_PASSWORD="$BANDWIDTH_SHARING_PASSWORD" -e DEVICE_NAME="$bs_device_name" "$bs_image"); then
        echo -e "${GREEN}Container bandwidthsharing$UNIQUE_ID$i started successfully.${NOCOLOUR}"
      else
        echo -e "${RED}Failed to start the Bandwidth Sharing container. Exiting..${NOCOLOUR}"
        exit 1
      fi
    fi
  fi

  # Starting NetYield container
  if [[ $NETYIELD_API_KEY ]]; then
    echo -e "${YELLOW}Starting NetYield container..${NOCOLOUR}"
    if [ "$container_pulled" = false ]; then
      sudo docker pull netyield/peer-client:latest
    fi
    mkdir -p "$PWD/$netyield_data_folder/data$i"
    sudo chmod -R 777 "$PWD/$netyield_data_folder/data$i"
    local netyield_hostname_args=()
    if [[ -z "$NETWORK_TUN" ]]; then
      netyield_hostname_args=(--hostname "$DEVICE_NAME")
    fi
    check_container_exists "netyield$UNIQUE_ID$i" netyield/peer-client:latest
    if CONTAINER_ID=$(sudo docker run -d $WATCH_TOWER_LABEL --name "netyield$UNIQUE_ID$i" --restart unless-stopped "${netyield_hostname_args[@]}" $NETWORK_TUN $LOGS_PARAM $DNS_VOLUME $APPARMOR_PARAM --read-only --tmpfs /tmp:size=16m,mode=1777 --cap-drop ALL --security-opt no-new-privileges:true -e NETYIELD_API_KEY="$NETYIELD_API_KEY" --mount "type=bind,source=$PWD/$netyield_data_folder/data$i,target=/var/lib/netyield" netyield/peer-client:latest); then
      echo -e "${GREEN}Container netyield$UNIQUE_ID$i started successfully.${NOCOLOUR}"
    else
      echo -e "${RED}Failed to start container for NetYield. Exiting..${NOCOLOUR}"
      exit 1
    fi
  else
    if [[ "$container_pulled" == false && "$ENABLE_LOGS" == true ]]; then
      echo -e "${ORANGE}NetYield API key is not configured. Ignoring NetYield..${NOCOLOUR}"
    fi
  fi

  # Starting Watchtower container for scoped floating-tag app images
  if [[ "$AUTO_UPDATE_CONTAINERS" == true && "$container_pulled" == false ]]; then
    echo -e "${YELLOW}Starting Internet Income Watchtower container..${NOCOLOUR}"
    sudo docker pull ghcr.io/nicholas-fedor/watchtower:nightly
    check_container_exists internetincomewatchtower$UNIQUE_ID
    if CONTAINER_ID=$(sudo docker run -d --name internetincomewatchtower$UNIQUE_ID $LOGS_PARAM $DNS_VOLUME $APPARMOR_PARAM --restart=always -e WATCHTOWER_CLEANUP=true --mount type=bind,source=/var/run/docker.sock,target=/var/run/docker.sock --no-healthcheck ghcr.io/nicholas-fedor/watchtower:nightly --scope $UNIQUE_ID --interval 86400); then
      echo -e "${GREEN}Container internetincomewatchtower$UNIQUE_ID started successfully.${NOCOLOUR}"
    else
      echo -e "${RED}Failed to start container for Watchtower. Exiting..${NOCOLOUR}"
      exit 1
    fi
  fi

  container_pulled=true
}

# Update and Install Docker
if [[ "$1" == "--install" ]]; then
  sudo apt-get update
  sudo apt-get -y install docker.io
  CPU_ARCH=`uname -m`
  if [ "$CPU_ARCH" == "aarch64" ] || [ "$CPU_ARCH" == "arm64" ]; then
    sudo docker run --privileged --rm tonistiigi/binfmt --install all
    sudo apt-get install qemu binfmt-support qemu-user-static
  fi
  # Check if Docker is installed
  if command -v docker &> /dev/null; then
    echo -e "${GREEN}Docker is installed.${NOCOLOUR}"
    docker --version
    exit 0
  else
    echo -e "${RED}Docker is not installed. There is a problem installing Docker.${NOCOLOUR}"
    echo "Please install Docker manually by following https://docs.docker.com/engine/install/"
    exit 1
  fi
fi

# Check if Docker is installed
if ! command -v docker &> /dev/null; then
  echo -e "${RED}Docker is not installed, without which the script cannot start. Exiting..${NOCOLOUR}"
  echo -e "To install Docker and its dependencies, please run the following command\n"
  echo -e "${YELLOW}sudo bash internetIncome.sh --install${NOCOLOUR}\n"
  exit 1
fi

if [[ "$1" == "--start" ]]; then
  echo -e "\n\nStarting.."
  _start_time=$SECONDS

  # Check if the required files are present
  for required_file in "${required_files[@]}"; do
    if [ ! -f "$required_file" ]; then
      echo -e "${RED}Required file $required_file does not exist, exiting..${NOCOLOUR}"
      exit 1
    fi
  done

  for file in "${files_to_be_removed[@]}"; do
    if [ -f "$file" ]; then
      echo -e "${RED}File $file still exists, there might be containers still running. Please stop them and delete before running the script. Exiting..${NOCOLOUR}"
      echo -e "To stop and delete containers run the following command\n"
      echo -e "${YELLOW}sudo bash internetIncome.sh --delete${NOCOLOUR}\n"
      exit 1
    fi
  done

  for folder in "${folders_to_be_removed[@]}"; do
    if [ -d "$folder" ]; then
      echo -e "${RED}Folder $folder still exists, there might be containers still running. Please stop them and delete before running the script. Exiting..${NOCOLOUR}"
      echo -e "To stop and delete containers run the following command\n"
      echo -e "${YELLOW}sudo bash internetIncome.sh --delete${NOCOLOUR}\n"
      exit 1
    fi
  done

  # Remove special characters ^M from properties file
  sed -i 's/\r//g' $properties_file

  # CPU architecture to get docker images
  CPU_ARCH=`uname -m`
  configure_apparmor true

  # Write current PID to file and clean it up automatically if startup exits early
  echo "$$" > $process_id_file
  trap 'rm -f "$process_id_file"' EXIT

  # Read the properties file and export variables to the current shell
  while IFS= read -r line; do
    # Ignore lines that start with #
    if [[ $line != '#'* ]]; then
        # Split the line at the first occurrence of =
        key="${line%%=*}"
        value="${line#*=}"
        # Trim leading and trailing whitespace from key and value
        key="${key#"${key%%[![:space:]]*}"}"
        key="${key%"${key##*[![:space:]]}"}"
        value="${value#"${value%%[![:space:]]*}"}"
        value="${value%"${value##*[![:space:]]}"}"
        # Ignore lines without a value after =
        if [[ -n $value ]]; then
            # Replace variables with their values
            value=$(eval "echo $value")
            # Export the key-value pairs as variables
            export "$key"="$value"
        fi
    fi
  done < $properties_file

  # Setting Device name
  if [[ ! $DEVICE_NAME ]]; then
    echo -e "${RED}Device Name is not configured. Using default name ${NOCOLOUR}ubuntu"
    DEVICE_NAME=ubuntu
  fi

  # Check if any enabled application needs a tunnel container or runs in aggregate proxy mode
  if is_tun_required; then
    TUN_CONTAINER_REQUIRED=true
  else
    TUN_CONTAINER_REQUIRED=false
    if ! is_proxy_mode_enabled; then
      echo -e "${RED}No applications are enabled. Exiting..${NOCOLOUR}"
      rm -f $process_id_file
      exit 1
    fi
  fi

  if [ "$USE_PROXIES" = true ]; then
    echo -e "${GREEN}USE_PROXIES is enabled, using proxies..${NOCOLOUR}"
    if [ ! -f "$proxies_file" ]; then
      echo -e "${RED}Proxies file $proxies_file does not exist, exiting..${NOCOLOUR}"
      exit 1
    fi

    # Remove special character ^M and trim space from proxies file
    sed -i 's/\r//g' $proxies_file
    sed -i 's/^[ \t]*//;s/[ \t]*$//' $proxies_file
    validate_proxies
    if [ "$TUN_CONTAINER_REQUIRED" = true ]; then
      i=0;
      while IFS= read -r line || [ -n "$line" ]; do
        if [[ "$line" =~ ^[^#].* ]]; then
          i=`expr $i + 1`
          start_containers "$i" "$line"
        fi
      done < $proxies_file
    else
      if ! grep -qEv '^[[:space:]]*(#|$)' "$proxies_file"; then
        echo -e "${RED}No proxies configured in $proxies_file. Exiting..${NOCOLOUR}"
        rm -f "$process_id_file"
        exit 1
      fi
      echo -e "${YELLOW}Only proxy mode apps are enabled. Skipping tunnel containers; apps will read $proxies_file directly..${NOCOLOUR}"
      start_containers
    fi
  else
    echo -e "${RED}USE_PROXIES is disabled, using direct internet connection..${NOCOLOUR}"
    start_containers
  fi
  # Remove Process file
  rm -f $process_id_file
  trap - EXIT
  _end_time=$SECONDS
  echo -e "${GREEN}All containers started in $(format_duration $((_end_time - _start_time))).${NOCOLOUR}"
  exit 0
fi

# Delete containers and networks
if [[ "$1" == "--delete" ]]; then
  echo -e "\n\nDeleting Containers and networks.."
  _start_time=$SECONDS
  # Check if there is already a running process
  if [ -f "$process_id_file" ]; then
    PID=$(cat "$process_id_file")
    PROC_DIR=$(pwdx "$PID" 2>/dev/null | awk '{print $2}')
    if [ "$PROC_DIR" = "$PWD" ]; then
      echo "There is already a running process (PID $PID)."
      echo "Do you want to stop it and continue? (yes/no)"
      # Prompt with 60-second timeout
      read -r -t 60 ANSWER
      if [ $? -ne 0 ]; then
        echo "No response within 60 seconds. Exiting."
        exit 1
      fi
      case "$ANSWER" in
        yes|y|Y)
          echo "Stopping process $PID..."
          kill "$PID" 2>/dev/null
          for _w in 1 2 3; do
            kill -0 "$PID" 2>/dev/null || break
            sleep 1
          done
          rm -f "$process_id_file"
          echo "Process stopped. Continuing..."
          ;;
        no|n|N)
          echo "Operation cancelled."
          exit 1
          ;;
        *)
          echo "Invalid response. Exiting."
          exit 1
          ;;
      esac
    fi
  fi

  # Delete containers by container names
  if [ -f "$container_names_file" ]; then
    for i in `cat $container_names_file`; do
      sudo docker rm -f $i
    done
    # Delete the container file
    rm $container_names_file
  fi

  # Delete networks
  if [ -f "$networks_file" ]; then
    for i in `cat $networks_file`; do
      sudo docker network rm $i
    done
    # Delete network file
    rm $networks_file
  fi

  # Delete files
  for file in "${files_to_be_removed[@]}"; do
    if [ -f "$file" ]; then
      rm $file
    fi
  done

  # Delete files for Docker-in-Docker
  configure_apparmor false
  sudo docker run --rm $APPARMOR_PARAM --mount type=bind,source="$PWD",target=/output docker:cli sh -c 'for file in "$@"; do if [ -f "/output/$file" ]; then rm "/output/$file"; fi; done' sh "${files_to_be_removed[@]}"

  # Delete folders
  folders_to_be_removed+=("${files_to_be_removed[@]}")
  for folder in "${folders_to_be_removed[@]}"; do
    if [ -d "$folder" ]; then
      rm -Rf $folder;
    fi
  done

  # Delete folders for Docker-in-Docker
  sudo docker run --rm $APPARMOR_PARAM --mount type=bind,source="$PWD",target=/output docker:cli sh -c 'for folder in "$@"; do if [ -d "/output/$folder" ]; then rm -rf "/output/$folder"; fi; done' sh "${folders_to_be_removed[@]}"

  # Delete stale containers using deleted parent network (network_mode: container:<parent> where parent no longer exists)
  echo -e "${YELLOW}Checking for stale containers...${NOCOLOUR}"
  declare -A existing
  declare -A container_data  # cid -> "name status netmode image"
  stale_cids=()
  # Single docker inspect call — add --type container to skip images/networks
  while read -r cid cname status netmode image; do
    cname="${cname#/}"
    existing["$cid"]=1
    existing["$cname"]=1
    container_data["$cid"]="$cname $status $netmode $image"
  done < <(sudo docker inspect --type container $(sudo docker ps -aq) --format '{{.Id}} {{.Name}} {{.State.Status}} {{.HostConfig.NetworkMode}} {{.Config.Image}}' 2>/dev/null)

  # Single pass — identify stale containers first, no deletion yet
  for cid in "${!container_data[@]}"; do
    read -r cname status netmode image <<< "${container_data[$cid]}"
    # Only process containers with network mode referencing another container
    [[ "$netmode" != container:* ]] && continue
    parent="${netmode#container:}"
    if [[ -z "${existing[$parent]}" ]]; then
      stale_cids+=("$cid")
    fi
  done

  if [ ${#stale_cids[@]} -eq 0 ]; then
    echo -e "${GREEN}No stale containers found.${NOCOLOUR}"
  else
    echo -e "${YELLOW}The following stale containers were found (parent network container no longer exists):${NOCOLOUR}"
    for cid in "${stale_cids[@]}"; do
      read -r cname status netmode image <<< "${container_data[$cid]}"
      echo -e "${YELLOW}  Name:${NOCOLOUR} $cname (${status})"
      echo -e "${YELLOW}  Network Mode:${NOCOLOUR} $netmode"
      echo -e "${YELLOW}  Image:${NOCOLOUR} $image"
    done
    echo -e "${YELLOW}Do you want to delete these stale containers? (yes/no)${NOCOLOUR}"
    read -r -t 60 CHOICE </dev/tty
    if [ $? -ne 0 ]; then
      echo -e "${RED}No response within 60 seconds. Skipping stale container deletion.${NOCOLOUR}"
    else
      case "$CHOICE" in
        yes|y|Y)
          echo -e "${YELLOW}Deleting stale containers. This may take a few minutes...${NOCOLOUR}"
          for cid in "${stale_cids[@]}"; do
            read -r cname status netmode image <<< "${container_data[$cid]}"
            echo -e "${YELLOW}Removing stale container:${NOCOLOUR} $cname ($status)"
            sudo docker rm -f "$cname"
          done
          echo -e "${GREEN}Stale container deletion completed successfully.${NOCOLOUR}"
          ;;
        no|n|N)
          echo -e "${YELLOW}Skipping stale container deletion.${NOCOLOUR}"
          ;;
        *)
          echo -e "${RED}Invalid response. Skipping stale container deletion.${NOCOLOUR}"
          ;;
      esac
    fi
  fi
  _end_time=$SECONDS
  echo -e "${GREEN}Delete completed in $(format_duration $((_end_time - _start_time))).${NOCOLOUR}"
  exit 0
fi

# Delete backup files and folders
if [[ "$1" == "--deleteBackup" ]]; then
  echo -e "\n\nDeleting backup folders and files.."

  # Check if previous files exist
  for file in "${files_to_be_removed[@]}"; do
    if [ -f "$file" ]; then
      echo -e "${RED}File $file still exists, there might be containers still running. Please stop them and delete before running the script. Exiting..${NOCOLOUR}"
      echo -e "To stop and delete containers run the following command\n"
      echo -e "${YELLOW}sudo bash internetIncome.sh --delete${NOCOLOUR}\n"
      exit 1
    fi
  done

  # Check if previous folders exist
  for folder in "${folders_to_be_removed[@]}"; do
    if [ -d "$folder" ]; then
      echo -e "${RED}Folder $folder still exists, there might be containers still running. Please stop them and delete before running the script. Exiting..${NOCOLOUR}"
      echo -e "To stop and delete containers run the following command\n"
      echo -e "${YELLOW}sudo bash internetIncome.sh --delete${NOCOLOUR}\n"
      exit 1
    fi
  done

  # Delete backup files
  for file in "${back_up_files[@]}"; do
    if [ -f "$file" ]; then
      rm $file
    fi
  done

  # Delete backup files for Docker-in-Docker
  configure_apparmor false
  sudo docker run --rm $APPARMOR_PARAM --mount type=bind,source="$PWD",target=/output docker:cli sh -c 'for file in "$@"; do if [ -f "/output/$file" ]; then rm "/output/$file"; fi; done' sh "${back_up_files[@]}"

  # Delete backup folders
  back_up_folders+=("${back_up_files[@]}")
  for folder in "${back_up_folders[@]}"; do
    if [ -d "$folder" ]; then
      rm -Rf $folder;
    fi
  done

  # Delete backup folders for Docker-in-Docker
  sudo docker run --rm $APPARMOR_PARAM --mount type=bind,source="$PWD",target=/output docker:cli sh -c 'for folder in "$@"; do if [ -d "/output/$folder" ]; then rm -rf "/output/$folder"; fi; done' sh "${back_up_folders[@]}"
  exit 0
fi

echo -e "Valid options are: ${RED}--start${NOCOLOUR}, ${RED}--delete${NOCOLOUR}, ${RED}--deleteBackup${NOCOLOUR}"
