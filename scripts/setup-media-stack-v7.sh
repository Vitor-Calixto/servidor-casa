#!/usr/bin/env bash
# =============================================================================
#  Media Stack v7 — menu (GPU, Lidarr, Homepage, FlareSolverr, VPN) + Seerr
#  + qBittorrent já configurado: salva em /data/torrents, para de semear
#    no ratio 1 ou após 24 h, e (opcional) senha fixa definida pelo menu.
#
#  Uso:   bash setup.sh      (como seu usuário normal, NÃO root)
#
#  Ao rodar, ele pergunta o que instalar. Sem VPN = tudo menos o qBittorrent.
#  Pode rodar de novo quando quiser para mudar as escolhas.
#  Pode rodar de novo quando quiser: ele regenera os .yml sem mexer na mídia.
# =============================================================================
set -euo pipefail

# ---------------------------- CONFIGURAÇÃO -----------------------------------
BASE_DIR="${BASE_DIR:-/data}"   # Mude se o HD de mídia estiver em outro lugar
TZ_LOCAL="America/Sao_Paulo"
BIND_IP="0.0.0.0"               # Coloque o IP do servidor para expor só nele
ENABLE_LIDARR=1                 # padrão do menu (1 = sim)
ENABLE_HOMEPAGE=1               # padrão do menu (1 = sim)
ENABLE_FLARESOLVERR=1           # padrão do menu (1 = sim)
# -----------------------------------------------------------------------------

STACK_DIR="$BASE_DIR/media-stack"
SERVICES_DIR="$STACK_DIR/services"
VPN_ENV="$STACK_DIR/vpn.env"

die()  { echo "❌ $*" >&2; exit 1; }
warn() { echo "⚠️  $*"; }

# ---------- 1. Pré-requisitos ------------------------------------------------
[[ $EUID -ne 0 ]] || die "Rode como seu usuário normal (o script usa sudo quando precisa)."
command -v docker >/dev/null || die "Docker não instalado."
docker compose version >/dev/null 2>&1 || die "Plugin 'docker compose' não encontrado."

COMPOSE_VER=$(docker compose version --short | sed 's/^v//')
if [[ "$(printf '%s\n2.20.0\n' "$COMPOSE_VER" | sort -V | head -1)" != "2.20.0" ]]; then
  die "Docker Compose $COMPOSE_VER é antigo. O 'include' exige 2.20 ou mais novo."
fi

# ---------- 2. Detecção automática -------------------------------------------
PUID=$(id -u)
PGID=$(id -g)

DEF_IF=$(ip route show default | awk '{print $5; exit}')
LAN_IP=$(ip -4 -o addr show dev "$DEF_IF" | awk '{print $4}' | cut -d/ -f1 | head -1)
LAN_SUBNET=$(ip -4 route show dev "$DEF_IF" scope link | awk '{print $1; exit}')
[[ -n "$LAN_IP" && -n "$LAN_SUBNET" ]] || die "Não consegui detectar o IP/sub-rede da rede local."

HAS_GPU=0
if [[ -d /dev/dri ]]; then
  HAS_GPU=1
  RENDER_GID=$(getent group render | cut -d: -f3 || true)
  [[ -n "$RENDER_GID" ]] || RENDER_GID=$(getent group video | cut -d: -f3)
else
  warn "/dev/dri não encontrado: o Jellyfin vai transcodificar só na CPU."
fi

echo "👤 UID=$PUID GID=$PGID | 🌐 $LAN_IP ($LAN_SUBNET) | 🎮 GPU: $([[ $HAS_GPU == 1 ]] && echo sim || echo não)"

# ---------- 2b. Menu de escolhas --------------------------------------------
INTERACTIVE=0; [[ -t 0 ]] && INTERACTIVE=1
ask() {   # ask "pergunta" s|n  -> sucesso se a resposta for sim
  local r def="$2" hint="s/N"
  [[ $def == s ]] && hint="S/n"
  if [[ $INTERACTIVE == 1 ]]; then
    read -rp "$1 [$hint]: " r
    r="${r:-$def}"
  else
    r="$def"
  fi
  [[ $r =~ ^[sSyY] ]]
}
need() {  # need "pergunta" VAR [-s]  -> lê um valor obrigatório
  local v=""
  while [[ -z "$v" ]]; do
    if [[ "${3:-}" == "-s" ]]; then read -rsp "$1: " v; echo; else read -rp "$1: " v; fi
    v="$(echo "$v" | tr -d '[:space:]')"
    [[ -n "$v" ]] || echo "   (obrigatório)"
  done
  printf -v "$2" '%s' "$v"
}
vpn_val() { { sudo grep -E "^$1=" "$VPN_ENV" 2>/dev/null || true; } | tail -1 | cut -d= -f2- | tr -d '[:space:]"'"'"; }

echo
echo "================ Escolhas ================"
if [[ $HAS_GPU == 1 ]] && ! ask "🎮 Vídeo/GPU detectado. Usar no Jellyfin?" s; then HAS_GPU=0; fi
if ask "🎵 Instalar o Lidarr (música)?" "$([[ $ENABLE_LIDARR == 1 ]] && echo s || echo n)"; then ENABLE_LIDARR=1; else ENABLE_LIDARR=0; fi
if ask "🏠 Instalar o Homepage (painel na porta 3000)?" "$([[ $ENABLE_HOMEPAGE == 1 ]] && echo s || echo n)"; then ENABLE_HOMEPAGE=1; else ENABLE_HOMEPAGE=0; fi
if ask "🛡️  Instalar o FlareSolverr (indexadores com Cloudflare)?" "$([[ $ENABLE_FLARESOLVERR == 1 ]] && echo s || echo n)"; then ENABLE_FLARESOLVERR=1; else ENABLE_FLARESOLVERR=0; fi

VPN_READY=0
if [[ -n "$(vpn_val VPN_SERVICE_PROVIDER)" && -n "$(vpn_val WIREGUARD_PRIVATE_KEY)" && -n "$(vpn_val WIREGUARD_ADDRESSES)" ]]; then
  VPN_READY=1
fi
echo
echo "🔒 VPN para o qBittorrent (torrent nunca roda sem ela):"
echo "   1) Sem VPN por enquanto (não instala o qBittorrent)"
echo "   2) Minha VPS com WireGuard (ex.: Contabo)"
echo "   3) Provedor de VPN (ProtonVPN, Mullvad, AirVPN...)"
DEF_VPN=1
if [[ $VPN_READY == 1 ]]; then echo "   4) Manter a VPN que já está configurada"; DEF_VPN=4; fi
VPN_CHOICE="$DEF_VPN"
if [[ $INTERACTIVE == 1 ]]; then
  read -rp "Escolha [$DEF_VPN]: " VPN_CHOICE
  VPN_CHOICE="${VPN_CHOICE:-$DEF_VPN}"
fi
[[ $VPN_CHOICE =~ ^[1-4]$ ]] || die "Opção de VPN inválida: $VPN_CHOICE"
[[ $VPN_CHOICE == 4 && $VPN_READY == 0 ]] && die "Não há VPN configurada para manter."

NEW_VPN_ENV=""
case "$VPN_CHOICE" in
  2)
    echo
    echo "Dica: envie pelo CasaOS o .conf gerado na VPS (ex.: para /DATA/AppData)."
    read -rp "Caminho do .conf do WireGuard (Enter = digitar os dados): " WG_CONF
    if [[ -n "$WG_CONF" ]]; then
      [[ -r "$WG_CONF" ]] || die "Não consegui ler $WG_CONF"
      conf_val() { { grep -iE "^[[:space:]]*$1[[:space:]]*=" "$WG_CONF" || true; } | head -1 | sed -E 's/^[^=]*=[[:space:]]*//' | tr -d '[:space:]\r'; }
      WG_PRIV=$(conf_val PrivateKey)
      WG_ADDR=$(conf_val Address | tr ',' '\n' | grep -m1 '\.' || true)
      WG_PUB=$(conf_val PublicKey)
      WG_PSK=$(conf_val PresharedKey)
      WG_EP=$(conf_val Endpoint)
      WG_EP_IP="${WG_EP%:*}"; WG_EP_PORT="${WG_EP##*:}"
      [[ -n "$WG_PRIV" && -n "$WG_ADDR" && -n "$WG_PUB" && -n "$WG_EP_IP" && -n "$WG_EP_PORT" ]] \
        || die "O .conf está incompleto (faltou PrivateKey, Address, PublicKey ou Endpoint)."
    else
      need "IP da VPS" WG_EP_IP
      read -rp "Porta do WireGuard na VPS [51820]: " WG_EP_PORT; WG_EP_PORT="${WG_EP_PORT:-51820}"
      need "PublicKey do servidor ([Peer] PublicKey)" WG_PUB
      read -rp "PresharedKey (Enter se não tiver): " WG_PSK; WG_PSK="$(echo "$WG_PSK" | tr -d '[:space:]')"
      need "PrivateKey do cliente ([Interface] PrivateKey, não aparece)" WG_PRIV -s
      need "Address do cliente (só IPv4, ex.: 10.66.66.2/32)" WG_ADDR
    fi
    NEW_VPN_ENV="VPN_SERVICE_PROVIDER=custom
VPN_TYPE=wireguard
WIREGUARD_PRIVATE_KEY=$WG_PRIV
WIREGUARD_ADDRESSES=$WG_ADDR
WIREGUARD_PUBLIC_KEY=$WG_PUB
WIREGUARD_ENDPOINT_IP=$WG_EP_IP
WIREGUARD_ENDPOINT_PORT=$WG_EP_PORT
VPN_PORT_FORWARDING=off"
    [[ -n "$WG_PSK" ]] && NEW_VPN_ENV+=$'\n'"WIREGUARD_PRESHARED_KEY=$WG_PSK"
    ;;
  3)
    echo
    echo "Nomes aceitos: https://github.com/qdm12/gluetun-wiki (ex.: protonvpn, mullvad, airvpn)"
    need "Provedor" VPN_PROV; VPN_PROV="${VPN_PROV,,}"
    need "PrivateKey do WireGuard (não aparece)" WG_PRIV -s
    need "Address (só IPv4, ex.: 10.2.0.2/32)" WG_ADDR
    read -rp "País do servidor [Brazil]: " VPN_COUNTRY; VPN_COUNTRY="${VPN_COUNTRY:-Brazil}"
    PF=off; ask "O provedor tem port forwarding (Proton/AirVPN)?" n && PF=on
    NEW_VPN_ENV="VPN_SERVICE_PROVIDER=$VPN_PROV
VPN_TYPE=wireguard
WIREGUARD_PRIVATE_KEY=$WG_PRIV
WIREGUARD_ADDRESSES=$WG_ADDR
SERVER_COUNTRIES=$VPN_COUNTRY
VPN_PORT_FORWARDING=$PF"
    ;;
esac

VPN_OK=0
[[ $VPN_CHOICE =~ ^[234]$ ]] && VPN_OK=1
QB_HASH=""
if [[ $VPN_OK == 1 ]]; then
  [[ -e /dev/net/tun ]] || die "/dev/net/tun não existe (necessário para a VPN)."
  command -v python3 >/dev/null || die "python3 não encontrado (sudo apt install python3)."
  echo
  if ask "🔑 Definir/trocar a senha do qBittorrent (usuário admin)?" n; then
    while :; do
      read -rsp "   Nova senha (mín. 6 caracteres, não aparece): " QB_P1; echo
      read -rsp "   Repita a senha: " QB_P2; echo
      if [[ ${#QB_P1} -lt 6 ]]; then echo "   Muito curta."; continue; fi
      [[ "$QB_P1" == "$QB_P2" ]] && break
      echo "   As senhas não batem, tente de novo."
    done
    # Mesmo formato que o qBittorrent grava: PBKDF2-SHA512, 100000 iterações
    QB_HASH=$(printf '%s' "$QB_P1" | python3 -c '
import base64, hashlib, os, sys
pw = sys.stdin.buffer.read(); salt = os.urandom(16)
dk = hashlib.pbkdf2_hmac("sha512", pw, salt, 100000, 64)
print("\"@ByteArray(%s:%s)\"" % (base64.b64encode(salt).decode(), base64.b64encode(dk).decode()))')
    unset QB_P1 QB_P2
  fi
fi
echo "=========================================="
echo

# ---------- 3. Pastas (sem chmod recursivo na mídia já existente) ------------
# Só ajusta dono/permissão das próprias pastas, nunca dos arquivos dentro delas.
# 2775 = setgid: arquivos novos herdam o grupo, o que mantém os hardlinks funcionando.
make_dirs() {
  for d in "$@"; do
    [[ -d "$d" ]] || sudo mkdir -p "$d"
    sudo chown "$PUID:$PGID" "$d"
    sudo chmod 2775 "$d"
  done
}

DIRS=(
  "$BASE_DIR"
  "$BASE_DIR/torrents" "$BASE_DIR/torrents/movies" "$BASE_DIR/torrents/tv"
  "$BASE_DIR/media"    "$BASE_DIR/media/movies"    "$BASE_DIR/media/tv"
  "$BASE_DIR/config"   "$BASE_DIR/cache" "$BASE_DIR/cache/jellyfin"
  "$STACK_DIR" "$SERVICES_DIR"
)
for app in gluetun qbittorrent jellyfin prowlarr radarr sonarr seerr; do
  DIRS+=("$BASE_DIR/config/$app")
done
if [[ $ENABLE_LIDARR == 1 ]]; then
  DIRS+=("$BASE_DIR/torrents/music" "$BASE_DIR/media/music" "$BASE_DIR/config/lidarr")
fi
[[ $ENABLE_HOMEPAGE == 1 ]] && DIRS+=("$BASE_DIR/config/homepage")
make_dirs "${DIRS[@]}"
sudo chown -R 1000:1000 "$BASE_DIR/config/seerr"   # exigência da imagem do Seerr

# ---------- 4. vpn.env (segredos ficam fora dos .yml) -----------------------
if [[ -n "$NEW_VPN_ENV" ]]; then
  ( umask 077; printf '%s\n' "$NEW_VPN_ENV" > "$VPN_ENV" )
  chmod 600 "$VPN_ENV"
  echo "🔒 VPN salva em $VPN_ENV"
fi

# ---------- 5. Geração dos arquivos de serviço ------------------------------
# Os valores são gravados direto nos .yml (sem variáveis ${...}). Assim não
# importa de qual pasta o Compose tenta ler o .env dentro do 'include'.

LOGGING='    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"'

LSIO_ENV="      - PUID=$PUID
      - PGID=$PGID
      - TZ=$TZ_LOCAL
      - UMASK=002"

INCLUDES=()
write_service() {   # $1 = nome do arquivo; conteúdo vem pelo stdin
  cat > "$SERVICES_DIR/$1.yml"
  INCLUDES+=("services/$1.yml")
}

# VPN + qBittorrent no MESMO arquivo (um depende da rede do outro)
# Só entra se a VPN estiver preenchida: torrent nunca roda fora da VPN.
if [[ $VPN_OK == 1 ]]; then
write_service downloads <<EOF
services:
  gluetun:
    image: qmcgaw/gluetun:latest
    container_name: gluetun
    cap_add:
      - NET_ADMIN
    devices:
      - /dev/net/tun:/dev/net/tun
    env_file:
      - $VPN_ENV
    environment:
      - TZ=$TZ_LOCAL
      - FIREWALL_OUTBOUND_SUBNETS=$LAN_SUBNET
    ports:
      - $BIND_IP:8080:8080        # WebUI do qBittorrent
    volumes:
      - $BASE_DIR/config/gluetun:/gluetun
    restart: unless-stopped
$LOGGING

  qbittorrent:
    image: lscr.io/linuxserver/qbittorrent:latest
    container_name: qbittorrent
    network_mode: "service:gluetun"   # sem VPN = sem internet (kill switch)
    depends_on:
      gluetun:
        condition: service_healthy    # usa o healthcheck que já vem na imagem
    environment:
$LSIO_ENV
      - WEBUI_PORT=8080
    volumes:
      - $BASE_DIR/config/qbittorrent:/config
      - $BASE_DIR/torrents:/data/torrents
    restart: unless-stopped
$LOGGING
EOF
fi

# Jellyfin (bloco de GPU só entra se existir /dev/dri)
GPU_BLOCK=""
if [[ $HAS_GPU == 1 ]]; then
  GPU_BLOCK="    group_add:
      - \"$RENDER_GID\"
    devices:
      - /dev/dri:/dev/dri"
fi

write_service jellyfin <<EOF
services:
  jellyfin:
    image: jellyfin/jellyfin:latest
    container_name: jellyfin
    user: "$PUID:$PGID"
    network_mode: host               # porta 8096 + descoberta na rede local
$GPU_BLOCK
    environment:
      - TZ=$TZ_LOCAL
    volumes:
      - $BASE_DIR/media:/media
      - $BASE_DIR/config/jellyfin:/config
      - $BASE_DIR/cache/jellyfin:/cache
    restart: unless-stopped
$LOGGING
EOF

write_service prowlarr <<EOF
services:
  prowlarr:
    image: lscr.io/linuxserver/prowlarr:latest
    container_name: prowlarr
    environment:
$LSIO_ENV
    ports:
      - $BIND_IP:9696:9696
    volumes:
      - $BASE_DIR/config/prowlarr:/config
    restart: unless-stopped
$LOGGING
EOF

# Radarr, Sonarr e Lidarr têm o mesmo formato
arr_service() {   # nome porta
  write_service "$1" <<EOF
services:
  $1:
    image: lscr.io/linuxserver/$1:latest
    container_name: $1
    environment:
$LSIO_ENV
    ports:
      - $BIND_IP:$2:$2
    volumes:
      - $BASE_DIR/config/$1:/config
      - $BASE_DIR:/data               # mesmo caminho do qBittorrent = hardlinks
    restart: unless-stopped
$LOGGING
EOF
}
arr_service radarr 7878
arr_service sonarr 8989
[[ $ENABLE_LIDARR == 1 ]] && arr_service lidarr 8686

# Seerr = sucessor oficial do Jellyseerr (o Jellyseerr 2.7.x não loga no Jellyfin 10.12+)
# Roda como UID 1000 (usuário "node"); a pasta de config precisa ser desse dono.
write_service seerr <<EOF
services:
  seerr:
    image: ghcr.io/seerr-team/seerr:latest
    container_name: seerr
    init: true
    environment:
      - LOG_LEVEL=info
      - TZ=$TZ_LOCAL
    ports:
      - $BIND_IP:5055:5055
    volumes:
      - $BASE_DIR/config/seerr:/app/config
    restart: unless-stopped
$LOGGING
EOF

if [[ $ENABLE_FLARESOLVERR == 1 ]]; then
  # Sem porta exposta: o Prowlarr acessa por http://flaresolverr:8191 na rede interna
  write_service flaresolverr <<EOF
services:
  flaresolverr:
    image: ghcr.io/flaresolverr/flaresolverr:latest
    container_name: flaresolverr
    environment:
      - LOG_LEVEL=info
      - TZ=$TZ_LOCAL
    restart: unless-stopped
$LOGGING
EOF
fi

if [[ $ENABLE_HOMEPAGE == 1 ]]; then
  write_service homepage <<EOF
services:
  homepage:
    image: ghcr.io/gethomepage/homepage:latest
    container_name: homepage
    environment:
      - PUID=$PUID
      - PGID=$PGID
      - HOMEPAGE_ALLOWED_HOSTS=$LAN_IP:3000,localhost:3000
    ports:
      - $BIND_IP:3000:3000
    volumes:
      - $BASE_DIR/config/homepage:/app/config
    restart: unless-stopped
$LOGGING
EOF
fi

# Remove arquivos de serviços desativados (ex.: lidarr.yml se ENABLE_LIDARR=0)
for f in "$SERVICES_DIR"/*.yml; do
  name="services/$(basename "$f")"
  [[ " ${INCLUDES[*]} " == *" $name "* ]] || rm -f "$f"
done

# ---------- 6. docker-compose.yml principal ---------------------------------
{
  echo "name: media-stack"
  echo "include:"
  for inc in "${INCLUDES[@]}"; do echo "  - $inc"; done
} > "$STACK_DIR/docker-compose.yml"

cd "$STACK_DIR"

# ---------- 7. Validação e subida -------------------------------------------
if [[ $VPN_OK == 0 ]]; then
  warn "VPN não configurada: gluetun e qBittorrent ficaram de fora."
  # Se antes tinha VPN e agora não, derruba os containers de download que sobraram
  sudo docker rm -f qbittorrent gluetun >/dev/null 2>&1 || true
fi

sudo docker rm -f jellyseerr >/dev/null 2>&1 || true   # antigo, trocado pelo Seerr (libera a porta 5055)
sudo docker compose config -q || die "docker compose config encontrou erros (veja acima)."
sudo docker compose up -d --remove-orphans

# ---------- 7b. Ajustes do qBittorrent ---------------------------------------
# Salvar em /data/torrents (senão ele usa /downloads, que o Sonarr/Radarr não
# enxergam), modo automático (pasta por categoria), parar de semear no ratio 1
# ou depois de 24 h, e a senha do menu (se definida).
QB_CONF="$BASE_DIR/config/qbittorrent/qBittorrent/qBittorrent.conf"
qb_ini() {   # qb_ini check|apply  [Seção]chave=valor ...  (check: sai 1 se falta mudar algo)
  sudo python3 - "$QB_CONF" "$@" <<'PYEOF'
import sys
path, mode, items = sys.argv[1], sys.argv[2], sys.argv[3:]
lines = open(path, encoding="utf-8").read().splitlines()
want = []
for it in items:
    sec, kv = it[1:].split("]", 1)
    k, v = kv.split("=", 1)
    want.append((sec, k, v))
def find(sec, k):
    cur = None
    for i, l in enumerate(lines):
        s = l.strip()
        if s.startswith("[") and s.endswith("]"):
            cur = s[1:-1]
        elif cur == sec and "=" in l and l.split("=", 1)[0].strip() == k:
            return i
    return None
changed = False
for sec, k, v in want:
    i = find(sec, k)
    if i is not None and lines[i].split("=", 1)[1] == v:
        continue
    changed = True
    if mode == "check":
        continue
    if i is not None:
        lines[i] = f"{k}={v}"
        continue
    try:
        h = lines.index(f"[{sec}]")
        j = h + 1
        while j < len(lines) and not lines[j].startswith("["):
            j += 1
        while j > h + 1 and lines[j - 1].strip() == "":
            j -= 1
        lines.insert(j, f"{k}={v}")
    except ValueError:
        lines += ["", f"[{sec}]", f"{k}={v}"]
if mode == "check":
    sys.exit(1 if changed else 0)
open(path, "w", encoding="utf-8").write("\n".join(lines) + "\n")
PYEOF
}
if [[ $VPN_OK == 1 ]]; then
  echo "⏳ Esperando o qBittorrent criar a configuração..."
  for _ in $(seq 1 60); do sudo test -s "$QB_CONF" && break; sleep 2; done
  if sudo test -s "$QB_CONF"; then
    QB_SET=(
      '[BitTorrent]Session\DefaultSavePath=/data/torrents'
      '[BitTorrent]Session\DisableAutoTMMByDefault=false'
      '[BitTorrent]Session\GlobalMaxRatio=1'
      '[BitTorrent]Session\GlobalMaxSeedingMinutes=1440'
      '[BitTorrent]Session\ShareLimitAction=Stop'
    )
    if [[ -n "$QB_HASH" ]]; then
      QB_SET+=('[Preferences]WebUI\Username=admin' "[Preferences]WebUI\\Password_PBKDF2=$QB_HASH")
    fi
    if qb_ini check "${QB_SET[@]}"; then
      echo "✅ qBittorrent já estava configurado."
    else
      # O qBittorrent regrava o arquivo ao fechar: precisa estar parado para editar
      sudo docker stop qbittorrent >/dev/null
      sudo cp -p "$QB_CONF" "$QB_CONF.bak"
      qb_ini apply "${QB_SET[@]}"
      sudo docker start qbittorrent >/dev/null
      echo "✅ qBittorrent ajustado (backup em $QB_CONF.bak)."
    fi
  else
    warn "qBittorrent não criou a configuração a tempo. Rode o script de novo daqui a pouco."
  fi
fi

# ---------- 8. Resumo --------------------------------------------------------
cat <<EOF

✅ Stack no ar! Acesse pelo navegador:
   Jellyfin     http://$LAN_IP:8096
   Seerr        http://$LAN_IP:5055
   Prowlarr     http://$LAN_IP:9696
   Radarr       http://$LAN_IP:7878
   Sonarr       http://$LAN_IP:8989
EOF
[[ $ENABLE_LIDARR == 1 ]]   && echo "   Lidarr       http://$LAN_IP:8686"
[[ $ENABLE_HOMEPAGE == 1 ]] && echo "   Homepage     http://$LAN_IP:3000"
[[ $ENABLE_FLARESOLVERR == 1 ]] && echo "   FlareSolverr no Prowlarr: http://flaresolverr:8191 (tag: flaresolverr)"

if [[ $VPN_OK == 0 ]]; then
  cat <<EOF

⏸️  Sem qBittorrent por enquanto. Quando tiver a VPN:
   rode de novo:  bash $(basename "$0")   e escolha a opção 2 ou 3
EOF
  exit 0
fi

cat <<EOF
   qBittorrent  http://$LAN_IP:8080

📁 Downloads em /data/torrents (categorias: radarr, tv-sonarr, lidarr)
🌱 Seeding para no ratio 1 ou após 24 h
EOF
if [[ -n "$QB_HASH" ]]; then
  echo "🔐 qBittorrent: usuário admin + a senha que você definiu agora"
  echo "   (atualize essa senha no Radarr/Sonarr/Lidarr › Settings › Download Clients)"
else
  cat <<EOF
🔐 Se ainda não fixou a senha do qBittorrent, veja a temporária:
   sudo docker logs qbittorrent 2>&1 | grep -i "temporary password" | tail -1
EOF
fi
cat <<EOF
🌐 Conferir a VPN (deve mostrar o IP da VPN, não o seu):
   sudo docker logs gluetun 2>&1 | grep -i "public ip address" | tail -1
EOF
