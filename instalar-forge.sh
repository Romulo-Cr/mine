#!/usr/bin/env bash
# Servidor de Minecraft 1.20.1 com Forge para Debian 13.
# Uso: sudo bash instalar-forge.sh
set -euo pipefail

VERSAO=1.20.1
FORGE=47.4.32
DIR=/opt/minecraft
UA="servidor-minecraft-caseiro/1.0"

passo() { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
aviso() { printf '\033[1;33mAviso: %s\033[0m\n' "$*"; }
erro()  { printf '\033[1;31mErro: %s\033[0m\n' "$*" >&2; exit 1; }

[ "$EUID" -eq 0 ] || erro "rode assim: sudo bash instalar-forge.sh"
[ "$(uname -m)" = x86_64 ] || erro "este script precisa de um Linux de 64 bits."
if [ -f "$DIR/.versao" ] && [ "$(cat "$DIR/.versao")" != "$VERSAO" ]; then
  erro "ja existe um servidor na versao $(cat "$DIR/.versao"). Trocar de versao pode estragar o mundo, entao parei aqui."
fi

# --- Perguntas -------------------------------------------------------------
echo "Vou instalar um servidor de Minecraft $VERSAO com Forge $FORGE em $DIR."
if ! grep -qs '^eula=true' "$DIR/eula.txt"; then
  echo "Para rodar um servidor, voce precisa aceitar o contrato da Mojang:"
  echo "  https://aka.ms/MinecraftEULA"
  read -rp "Voce aceita? (digite sim): " r
  [ "${r,,}" = sim ] || erro "sem aceitar o contrato, o servidor nao liga."
fi
NICK=""
if [ ! -f "$DIR/whitelist.json" ]; then
  while :; do
    read -rp "Seu nick no Minecraft (voce sera o admin): " NICK
    [[ "$NICK" =~ ^[A-Za-z0-9_]{3,16}$ ]] && break
    echo "Nick invalido: use de 3 a 16 letras, numeros ou _."
  done
fi

# --- Programas -------------------------------------------------------------
passo "Instalando programas (Java 17 e utilitarios)"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y curl jq gnupg ca-certificates
. /etc/os-release
curl -fsSL https://packages.adoptium.net/artifactory/api/gpg/key/public | gpg --dearmor --yes -o /usr/share/keyrings/adoptium.gpg
chmod 0644 /usr/share/keyrings/adoptium.gpg
echo "deb [signed-by=/usr/share/keyrings/adoptium.gpg] https://packages.adoptium.net/artifactory/deb $VERSION_CODENAME main" > /etc/apt/sources.list.d/adoptium.list
apt-get update
apt-get install -y temurin-17-jre
JAVA=$(find /usr/lib/jvm -path '*temurin-17*/bin/java' | head -n 1)
[ -x "$JAVA" ] || erro "o Java 17 nao foi instalado."

passo "Ligando a memoria comprimida (zram)"
if apt-get install -y systemd-zram-generator; then
  printf '[zram0]\nzram-size = ram / 2\ncompression-algorithm = zstd\n' > /etc/systemd/zram-generator.conf
  systemctl daemon-reload
  systemctl start systemd-zram-setup@zram0.service || aviso "a zram so vai ligar depois de reiniciar."
else
  aviso "zram nao instalada; o servidor funciona mesmo assim."
fi

# --- Memoria ---------------------------------------------------------------
TOTAL=$(awk '/^MemTotal/ {print int($2/1024)}' /proc/meminfo)
VISAO=8; SIMULACAO=6
if   [ "$TOTAL" -lt 3300 ];  then HEAP=1536; VISAO=5; SIMULACAO=4
elif [ "$TOTAL" -lt 5000 ];  then HEAP=2560; VISAO=6; SIMULACAO=5
elif [ "$TOTAL" -lt 7000 ];  then HEAP=3584; VISAO=7; SIMULACAO=5
elif [ "$TOTAL" -lt 14000 ]; then HEAP=5120
else HEAP=8192; fi
echo "RAM do PC: ${TOTAL} MB. Reservada para o Minecraft: ${HEAP} MB."

# --- Servidor --------------------------------------------------------------
passo "Instalando o Forge $FORGE (alguns minutos)"
id minecraft >/dev/null 2>&1 || useradd --system --home-dir "$DIR" --shell /usr/sbin/nologin minecraft
mkdir -p "$DIR/mods" "$DIR/backups" "$DIR/.mods"
ARGS="libraries/net/minecraftforge/forge/$VERSAO-$FORGE/unix_args.txt"
if [ ! -f "$DIR/$ARGS" ]; then
  URL="https://maven.minecraftforge.net/net/minecraftforge/forge/$VERSAO-$FORGE/forge-$VERSAO-$FORGE-installer.jar"
  curl -fL -A "$UA" -o "$DIR/forge-installer.jar" "$URL"
  SHA=$(curl -fsSL -A "$UA" "$URL.sha1")
  sha1sum --status -c <<<"${SHA:0:40}  $DIR/forge-installer.jar" || erro "o instalador do Forge veio corrompido. Rode de novo."
  chown -R minecraft:minecraft "$DIR"
  (cd "$DIR" && runuser -u minecraft -- "$JAVA" -jar forge-installer.jar --installServer) || erro "a instalacao do Forge falhou. Confira a internet e rode de novo."
  rm -f "$DIR/forge-installer.jar"
  [ -f "$DIR/$ARGS" ] || erro "o Forge nao criou os arquivos esperados."
fi
echo "$VERSAO" > "$DIR/.versao"
echo "eula=true" > "$DIR/eula.txt"

if [ ! -f "$DIR/server.properties" ]; then
  cat > "$DIR/server.properties" <<EOF
motd=Servidor da galera
max-players=6
view-distance=$VISAO
simulation-distance=$SIMULACAO
online-mode=true
white-list=true
enforce-whitelist=true
spawn-protection=0
allow-flight=true
max-tick-time=180000
difficulty=normal
EOF
fi

if [ ! -f "$DIR/servidor.conf" ]; then
  cat > "$DIR/servidor.conf" <<EOF
# HEAP: memoria do Minecraft, em MB. Depois de mudar: mine reiniciar
HEAP=$HEAP
# BACKUPS: quantas copias do mundo guardar
BACKUPS=7
EOF
fi
cat > "$DIR/iniciar.sh" <<EOF
#!/bin/sh
exec "$JAVA" -Xms\${HEAP}M -Xmx\${HEAP}M -XX:+UseG1GC -XX:+ParallelRefProcEnabled \\
  -XX:MaxGCPauseMillis=200 -XX:+DisableExplicitGC -Dterminal.jline=false -Dterminal.ansi=false \\
  @$ARGS nogui
EOF
chmod 755 "$DIR/iniciar.sh"

# --- Comando "mine" --------------------------------------------------------
passo "Criando o comando mine"
cat > /usr/local/bin/mine <<'MINE'
#!/usr/bin/env bash
set -euo pipefail
[ "$EUID" -eq 0 ] || exec sudo "$0" "$@"

DIR=/opt/minecraft
FIFO=/run/minecraft.console
API=https://api.modrinth.com/v2
UA="servidor-minecraft-caseiro/1.0"
VERSAO=$(cat "$DIR/.versao")
declare -A VISTOS=()

erro() { echo "Erro: $*" >&2; exit 1; }
ligado() { systemctl is-active --quiet minecraft.service; }
console() {
  ligado || erro "o servidor esta desligado. Ligue com: mine ligar"
  timeout 5 bash -c 'printf "%s\n" "$1" > "$2"' _ "$*" "$FIFO" || erro "o console nao respondeu."
}
nick_ok() { [[ "${1:-}" =~ ^[A-Za-z0-9_]{3,16}$ ]] || erro "nick invalido: ${1:-vazio}"; }
api() { curl -fsSL -A "$UA" "$@"; }

baixar_mod() { # slug, id ou link do Modrinth
  local alvo="${1%%\?*}" proj id slug titulo lado cliente v url sha arq antigo dep
  alvo="${alvo%/}"
  if [[ "$alvo" == *modrinth.com/* ]]; then
    alvo=$(sed -E 's#.*modrinth\.com/[a-z]+/([^/]+).*#\1#' <<<"$alvo")
  fi
  [[ "$alvo" =~ ^[A-Za-z0-9_.!@\$+\'-]+$ ]] || { echo "x  nome invalido: $1"; return 1; }
  proj=$(api "$API/project/$alvo") || { echo "x  $alvo: nao encontrei no Modrinth"; return 1; }
  id=$(jq -r .id <<<"$proj"); slug=$(jq -r .slug <<<"$proj"); titulo=$(jq -r .title <<<"$proj")
  lado=$(jq -r .server_side <<<"$proj"); cliente=$(jq -r .client_side <<<"$proj")
  [ -z "${VISTOS[$id]:-}" ] || return 0
  VISTOS[$id]=1
  if [ "$lado" = unsupported ]; then
    echo "-  $titulo: so funciona no jogo de cada um, nao vai no servidor"; return 0
  fi
  v=$(api -G "$API/project/$id/version" \
        --data-urlencode 'loaders=["forge"]' \
        --data-urlencode "game_versions=[\"$VERSAO\"]" \
      | jq -c '([.[]|select(.version_type=="release")]+[.[]|select(.version_type=="beta")]+.)[0] // empty') || return 1
  [ -n "$v" ] || { echo "x  $titulo: ainda nao tem versao Forge para $VERSAO"; return 1; }
  while read -r dep; do
    [ -z "$dep" ] || baixar_mod "$dep" || { echo "x  $titulo: faltou uma dependencia, nao instalei"; return 1; }
  done < <(jq -r '.dependencies[]|select(.dependency_type=="required")|.project_id // empty' <<<"$v")
  url=$(jq -r '([.files[]|select(.primary)]+.files)[0].url' <<<"$v")
  sha=$(jq -r '([.files[]|select(.primary)]+.files)[0].hashes.sha512' <<<"$v")
  arq=$(jq -r '([.files[]|select(.primary)]+.files)[0].filename' <<<"$v"); arq=$(basename -- "$arq")
  antigo=$(jq -r .arquivo "$DIR/.mods/$id" 2>/dev/null || true)
  if [ "$antigo" = "$arq" ] && [ -f "$DIR/mods/$arq" ]; then echo "=  $titulo: ja esta atualizado"; return 0; fi
  api -o "$DIR/.mods/baixando.tmp" "$url" || { echo "x  $titulo: falha ao baixar"; return 1; }
  if ! sha512sum --status -c <<<"$sha  $DIR/.mods/baixando.tmp"; then
    rm -f "$DIR/.mods/baixando.tmp"; echo "x  $titulo: arquivo corrompido, tente de novo"; return 1
  fi
  [ -z "$antigo" ] || rm -f -- "$DIR/mods/$antigo"
  mv -- "$DIR/.mods/baixando.tmp" "$DIR/mods/$arq"
  jq -n --arg s "$slug" --arg t "$titulo" --arg a "$arq" --arg c "$cliente" \
    '{slug:$s,titulo:$t,arquivo:$a,cliente:$c}' > "$DIR/.mods/$id"
  chown -R minecraft:minecraft "$DIR/mods" "$DIR/.mods"
  echo "ok $titulo"
}

fichas() { find "$DIR/.mods" -maxdepth 1 -type f ! -name '*.tmp'; }

fazer_backup() {
  [ -d "$DIR/world" ] || erro "ainda nao existe mundo para copiar."
  local precisa livre nome inicio manter rc=0 itens=(world mods server.properties whitelist.json ops.json)
  manter=$(sed -n 's/^BACKUPS=\([1-9][0-9]*\)$/\1/p' "$DIR/servidor.conf"); manter=${manter:-7}
  [ ! -d "$DIR/config" ] || itens+=(config)
  precisa=$(du -sk "$DIR/world" | cut -f1); livre=$(df -Pk "$DIR/backups" | awk 'NR==2{print $4}')
  [ "$livre" -gt $((precisa + 524288)) ] || erro "pouco espaco no disco para o backup."
  nome="$DIR/backups/mundo-$(date +%Y-%m-%d_%Hh%M%S).tar.gz"
  if ligado; then
    trap 'console save-on || true' EXIT
    inicio=$(date '+%Y-%m-%d %H:%M:%S')
    console save-off; console save-all flush
    for _ in $(seq 60); do
      if grep -q 'Saved the game' < <(journalctl -u minecraft.service --since "$inicio" -o cat --no-pager); then break; fi
      sleep 1
    done
  fi
  nice -n 15 tar -czf "$nome.tmp" -C "$DIR" "${itens[@]}" || rc=$?
  [ "$rc" -le 1 ] || { rm -f "$nome.tmp"; erro "o backup falhou."; }
  mv "$nome.tmp" "$nome"
  find "$DIR/backups" -name 'mundo-*.tar.gz' | sort -r | tail -n "+$((manter + 1))" | xargs -r -d '\n' rm -f --
  echo "Backup pronto: $nome ($(du -h "$nome" | cut -f1))"
}

restaurar() {
  local arq velho
  arq="$DIR/backups/$(basename -- "${1:-}")"
  if [ -z "${1:-}" ]; then
    echo "Escolha um: mine restaurar NOME-DO-ARQUIVO"; ls -1r "$DIR/backups"; return
  fi
  [ -f "$arq" ] || erro "nao achei esse backup. Veja a lista com: mine restaurar"
  tar -tzf "$arq" >/dev/null || erro "esse backup esta corrompido."
  systemctl stop minecraft.service
  velho="$DIR/world.antes-$(date +%Y-%m-%d_%Hh%M%S)"
  [ ! -d "$DIR/world" ] || mv "$DIR/world" "$velho"
  tar -xzf "$arq" -C "$DIR" world
  chown -R minecraft:minecraft "$DIR/world"
  systemctl start minecraft.service
  echo "Mundo restaurado. O anterior ficou guardado em $velho"
}

mundo_novo() {
  local r velho
  read -rp "Isto comeca um mundo do zero (o atual fica guardado). Digite sim: " r
  [ "${r,,}" = sim ] || erro "cancelado, nada mudou."
  systemctl stop minecraft.service
  velho="$DIR/world.antes-$(date +%Y-%m-%d_%Hh%M%S)"
  [ ! -d "$DIR/world" ] || { mv "$DIR/world" "$velho"; echo "Mundo anterior guardado em $velho"; }
  if [ -n "${1:-}" ]; then
    [[ "$1" =~ ^-?[A-Za-z0-9_]+$ ]] || erro "seed invalida: use so letras e numeros."
    sed -i '/^level-seed=/d' "$DIR/server.properties"; echo "level-seed=$1" >> "$DIR/server.properties"
  fi
  systemctl start minecraft.service
  echo "Criando o mundo novo. Acompanhe com: mine log"
}

arquivo_mod() {
  local f
  for f in "$@"; do
    [[ "$f" == *.jar && -f "$f" ]] || erro "nao e um arquivo .jar: $f"
    install -o minecraft -g minecraft -m 644 -- "$f" "$DIR/mods/"; echo "ok $(basename -- "$f")"
  done
  echo "Para valer, rode: mine reiniciar"
}

cmd="${1:-ajuda}"; shift || true
case "$cmd" in
  ligar)     systemctl start minecraft.service; echo "Ligando. Acompanhe com: mine log" ;;
  desligar)  systemctl stop minecraft.service; echo "Desligado, mundo salvo." ;;
  reiniciar) systemctl restart minecraft.service; echo "Reiniciando. Acompanhe com: mine log" ;;
  status)    if ligado; then echo "Servidor LIGADO (Minecraft $VERSAO)"; else echo "Servidor DESLIGADO"; fi
             free -h | awk 'NR==2{print "RAM usada: "$3" de "$2}'; df -h "$DIR" | awk 'NR==2{print "Disco livre: "$4}' ;;
  log)       exec journalctl -u minecraft.service -n 60 -f -o cat ;;
  cmd)       [ $# -gt 0 ] || erro "exemplo: mine cmd time set day"; console "$*" ;;
  amigo)     nick_ok "${1:-}"; console "whitelist add $1"; echo "$1 pode entrar." ;;
  tirar)     nick_ok "${1:-}"; console "whitelist remove $1"; echo "$1 nao pode mais entrar." ;;
  admin)     nick_ok "${1:-}"; console "op $1"; echo "$1 agora e admin." ;;
  mod)       [ $# -gt 0 ] || erro "exemplo: mine mod waystones"
             falhas=0; for m in "$@"; do baixar_mod "$m" || falhas=1; done
             echo "Para valer, rode: mine reiniciar"; exit $falhas ;;
  arquivo)   [ $# -gt 0 ] || erro "exemplo: mine arquivo mod.jar"; arquivo_mod "$@" ;;
  mundo-novo) mundo_novo "${1:-}" ;;
  mods)      fichas | while read -r f; do jq -r '"\(.titulo) (\(.slug)) - no PC dos amigos: \(if .cliente=="required" then "OBRIGATORIO" elif .cliente=="unsupported" then "nao" else "opcional" end)"' "$f"; done | sort ;;
  remover)   achou=0; while read -r f; do
               if [ "$(jq -r .slug "$f")" = "${1:-}" ]; then
                 rm -f -- "$DIR/mods/$(jq -r .arquivo "$f")" "$f"; achou=1; fi
             done < <(fichas)
             [ $achou = 1 ] || erro "nao achei esse mod. Veja os nomes com: mine mods"
             echo "Removido. Para valer, rode: mine reiniciar" ;;
  atualizar) while read -r f; do baixar_mod "$(basename "$f")" || true; done < <(fichas)
             echo "Para valer, rode: mine reiniciar" ;;
  backup)    fazer_backup ;;
  restaurar) restaurar "${1:-}" ;;
  *) cat <<'AJUDA'
mine ligar | desligar | reiniciar | status
mine log                 ver o que esta acontecendo (Ctrl+C para sair)
mine amigo NICK          deixar um amigo entrar
mine tirar NICK          tirar da lista
mine admin NICK          dar poderes de admin
mine mod NOME [NOME...]  instalar mods do Modrinth (nome ou link)
mine arquivo MOD.jar     instalar um mod baixado de outro site
mine mods                listar os mods do Modrinth
mine remover NOME        remover um mod
mine atualizar           atualizar todos os mods
mine cmd COMANDO         mandar um comando do jogo, sem a barra
mine mundo-novo [SEED]   comecar um mundo do zero
mine backup              copiar o mundo agora
mine restaurar [ARQUIVO] listar ou voltar um backup
AJUDA
  ;;
esac
MINE
chmod 755 /usr/local/bin/mine

# --- Ligar sozinho e backup diario ----------------------------------------
passo "Configurando para ligar sozinho"
cat > /etc/systemd/system/minecraft.socket <<'EOF'
[Unit]
Description=Console do servidor de Minecraft

[Socket]
ListenFIFO=/run/minecraft.console
SocketMode=0600
RemoveOnStop=true
FlushPending=true
EOF
cat > /etc/systemd/system/minecraft.service <<'EOF'
[Unit]
Description=Servidor de Minecraft
Wants=network-online.target
After=network-online.target

[Service]
User=minecraft
WorkingDirectory=/opt/minecraft
EnvironmentFile=/opt/minecraft/servidor.conf
Sockets=minecraft.socket
StandardInput=socket
StandardOutput=journal
StandardError=journal
ExecStart=/opt/minecraft/iniciar.sh
SuccessExitStatus=0 143
TimeoutStopSec=180
Restart=on-failure
RestartSec=20
NoNewPrivileges=true
ProtectSystem=full
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
cat > /etc/systemd/system/minecraft-backup.service <<'EOF'
[Unit]
Description=Backup do mundo de Minecraft

[Service]
Type=oneshot
ExecStart=/usr/local/bin/mine backup
EOF
cat > /etc/systemd/system/minecraft-backup.timer <<'EOF'
[Unit]
Description=Backup diario do mundo de Minecraft

[Timer]
OnCalendar=*-*-* 05:00:00
Persistent=true

[Install]
WantedBy=timers.target
EOF
systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target >/dev/null 2>&1 || true

chown -R minecraft:minecraft "$DIR"
passo "Instalando os mods de desempenho"
/usr/local/bin/mine mod modernfix ferrite-core radium chunky || aviso "algum mod nao entrou; veja as linhas com x acima."

systemctl daemon-reload
systemctl enable minecraft.service minecraft-backup.timer
systemctl start minecraft-backup.timer
INICIO=$(date '+%Y-%m-%d %H:%M:%S')
systemctl restart minecraft.service

passo "Primeira partida: carregando o Forge e criando o mundo (pode levar uns 10 minutos)"
PRONTO=0
for _ in $(seq 180); do
  if grep -q 'Done (' < <(journalctl -u minecraft.service --since "$INICIO" -o cat --no-pager); then PRONTO=1; break; fi
  systemctl is-failed --quiet minecraft.service && break
  printf '.'; sleep 5
done
echo
[ "$PRONTO" = 1 ] || erro "o servidor nao terminou de ligar. Veja o motivo com: mine log"
if [ -n "$NICK" ]; then mine amigo "$NICK"; mine admin "$NICK"; fi

# --- playit.gg -------------------------------------------------------------
passo "Instalando o playit.gg (para os amigos entrarem pela internet)"
if curl -fsSL https://packages.playit.gg/keys/playit.gpg | gpg --dearmor --yes -o /usr/share/keyrings/playit.gpg \
   && chmod 0644 /usr/share/keyrings/playit.gpg \
   && curl -fsSL -o /etc/apt/sources.list.d/playit.list https://packages.playit.gg/repo-files/playit-debian.list \
   && apt-get update && apt-get install -y playit; then
  systemctl enable --now playit || aviso "ligue o playit com: sudo systemctl enable --now playit"
else
  rm -f /etc/apt/sources.list.d/playit.list
  aviso "o playit nao instalou. O servidor ja funciona na sua rede; veja playit.gg/download/linux"
fi

passo "Pronto!"
echo "Na sua rede, conecte em: $(hostname -I | awk '{print $1}')"
echo "Para os amigos de fora:  sudo playit setup"
echo "Todos os comandos:       mine ajuda"
