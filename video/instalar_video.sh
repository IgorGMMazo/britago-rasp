#!/usr/bin/env bash
# =============================================================================
# Vídeo ao vivo da boca do britador para o painel (britador-monitor)
#
#   UNVR (UniFi Protect, RTSPS) ──► go2rtc ──► filtro (Caddy) ──► Cloudflare Tunnel ──► painel
#
# - go2rtc: pega o stream da câmera e entrega ao navegador (MSE por WebSocket),
#   sem reconverter o vídeo. Só escuta em 127.0.0.1.
# - Caddy: deixa passar SOMENTE /api/ws?src=britador. A API do go2rtc aceita
#   fontes arbitrárias (inclusive executar comandos), então ela nunca é exposta.
# - cloudflared: publica o filtro na internet sem abrir porta no firewall.
#
# Uso (no Raspberry, dentro da pasta do projeto):
#   sudo bash video/instalar_video.sh                 # instala go2rtc + filtro
#   sudo bash video/instalar_video.sh <TOKEN_TUNEL>   # idem + túnel da Cloudflare
#   sudo bash video/instalar_video.sh --pedir-token   # idem, pergunta o token sem mostrar
#                                                     # (aceita a linha "cloudflared service install eyJ..." inteira)
# Pode rodar de novo quando quiser (atualiza a configuração).
# Passo a passo completo: video/LEIAME.md
# =============================================================================
set -euo pipefail

GO2RTC_VERSAO="v1.9.15"
NOME_STREAM="${VIDEO_STREAM_NOME:-britador}"
PORTA_GO2RTC=1984
PORTA_FILTRO=1985
DIR_CONF=/etc/britago-video
USUARIO=britago-video
TOKEN_TUNEL="${1:-${CLOUDFLARE_TUNNEL_TOKEN:-}}"

if [ "$TOKEN_TUNEL" = "--pedir-token" ]; then
  read -rsp "Cole o token do túnel (pode ser a linha 'cloudflared service install ...' inteira): " TOKEN_TUNEL </dev/tty
  echo
  TOKEN_TUNEL="${TOKEN_TUNEL//$'\r'/}"
  TOKEN_TUNEL="${TOKEN_TUNEL%"${TOKEN_TUNEL##*[![:space:]]}"}"   # tira espaços do fim
  TOKEN_TUNEL="${TOKEN_TUNEL##* }"                                  # fica só a última palavra: o token
  if [[ "$TOKEN_TUNEL" != eyJ* ]]; then echo "❌ Isso não parece o token do túnel (ele começa com eyJ)."; exit 1; fi
fi

if [ "$(id -u)" -ne 0 ]; then echo "❌ Rode com sudo: sudo bash video/instalar_video.sh"; exit 1; fi

RAIZ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ ! -f "$RAIZ/.env" ]; then echo "❌ Não achei $RAIZ/.env (o mesmo usado pelo detector)."; exit 1; fi

# lê só as variáveis de vídeo do .env (sem executar o arquivo inteiro)
ler_env(){ grep -E "^$1=" "$RAIZ/.env" | tail -1 | cut -d= -f2- | sed -e 's/^["'\'']//' -e 's/["'\'']$//' || true; }
FONTE="$(ler_env VIDEO_RTSP_URL)"
[ -z "$FONTE" ] && FONTE="$(ler_env CAMERA_INDEX)"
if [[ ! "$FONTE" =~ ^rtsps?:// ]]; then
  echo "❌ Defina VIDEO_RTSP_URL no .env com o link RTSP da câmera (UniFi Protect → câmera → Configurações → Avançado → RTSP)."
  echo "   Achei: '${FONTE:-vazio}'"
  exit 1
fi
# UniFi usa RTSPS com certificado próprio: no go2rtc isso é rtspx:// (TLS sem verificar certificado) e sem ?enableSrtp
FONTE_GO2RTC="$(echo "$FONTE" | sed -E 's#^rtsps://#rtspx://#; s#[?&]enableSrtp##')"

echo "=== [1/5] go2rtc $GO2RTC_VERSAO ==="
case "$(uname -m)" in
  aarch64|arm64) ARQ=arm64 ;;
  armv7l|armv6l) ARQ=arm ;;
  x86_64)        ARQ=amd64 ;;
  *) echo "❌ Arquitetura não suportada: $(uname -m)"; exit 1 ;;
esac
VERSAO_ATUAL="$(/usr/local/bin/go2rtc -version 2>/dev/null || true)"
if [[ "$VERSAO_ATUAL" != *"${GO2RTC_VERSAO#v}"* ]]; then
  curl -fL --retry 3 -o /tmp/go2rtc "https://github.com/AlexxIT/go2rtc/releases/download/${GO2RTC_VERSAO}/go2rtc_linux_${ARQ}"
  install -m 0755 /tmp/go2rtc /usr/local/bin/go2rtc && rm -f /tmp/go2rtc
fi
/usr/local/bin/go2rtc -version || true

echo "=== [2/5] Usuário e configuração ==="
id "$USUARIO" >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin "$USUARIO"
install -d -m 0750 -o root -g "$USUARIO" "$DIR_CONF"
cat > "$DIR_CONF/go2rtc.yaml" <<EOF
# Gerado por video/instalar_video.sh — edite o .env e rode o script de novo.
api:
  listen: "127.0.0.1:${PORTA_GO2RTC}"   # só local; a internet chega pelo filtro
  origin: "*"                           # o painel está em outro domínio
rtsp:
  listen: ""                            # servidor RTSP desligado
webrtc:
  listen: ""                            # WebRTC desligado (vai por WebSocket)
srtp:
  listen: ""
log:
  level: info
streams:
  ${NOME_STREAM}: ${FONTE_GO2RTC}
EOF
chown root:"$USUARIO" "$DIR_CONF/go2rtc.yaml"; chmod 0640 "$DIR_CONF/go2rtc.yaml"   # tem o token da câmera

cat > /etc/systemd/system/britago-go2rtc.service <<EOF
[Unit]
Description=Britago: go2rtc (vídeo ao vivo da boca do britador)
After=network-online.target
Wants=network-online.target

[Service]
User=${USUARIO}
ExecStart=/usr/local/bin/go2rtc -config ${DIR_CONF}/go2rtc.yaml
Restart=always
RestartSec=5
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
EOF

echo "=== [3/5] Filtro (Caddy) ==="
CADDY_NOVO=0
if ! command -v caddy >/dev/null 2>&1; then apt-get update && apt-get install -y caddy; CADDY_NOVO=1; fi
# o pacote cria um site padrão na porta 80; se fomos nós que instalamos, desligamos ele
if [ "$CADDY_NOVO" = 1 ]; then systemctl disable --now caddy >/dev/null 2>&1 || true; fi
cat > "$DIR_CONF/Caddyfile" <<EOF
{
	admin off
	auto_https off
}

:${PORTA_FILTRO} {
	bind 127.0.0.1

	# único caminho liberado: o vídeo do britador por WebSocket
	@video {
		path /api/ws
		query src=${NOME_STREAM}
	}
	handle @video {
		reverse_proxy 127.0.0.1:${PORTA_GO2RTC}
	}

	handle /saude {
		respond "ok" 200
	}

	handle {
		respond 404
	}
}
EOF
chown root:"$USUARIO" "$DIR_CONF/Caddyfile"; chmod 0640 "$DIR_CONF/Caddyfile"

cat > /etc/systemd/system/britago-video-filtro.service <<EOF
[Unit]
Description=Britago: filtro do vídeo (só libera o stream do britador)
After=britago-go2rtc.service
Requires=britago-go2rtc.service

[Service]
User=${USUARIO}
StateDirectory=britago-video
Environment=XDG_DATA_HOME=/var/lib/britago-video XDG_CONFIG_HOME=/var/lib/britago-video
ExecStart=/usr/bin/caddy run --config ${DIR_CONF}/Caddyfile --adapter caddyfile
Restart=always
RestartSec=5
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable britago-go2rtc britago-video-filtro >/dev/null
systemctl restart britago-go2rtc britago-video-filtro

echo "=== [4/5] Túnel da Cloudflare ==="
if [ -n "$TOKEN_TUNEL" ]; then
  if ! command -v cloudflared >/dev/null 2>&1; then
    mkdir -p --mode=0755 /usr/share/keyrings
    curl -fsSL https://pkg.cloudflare.com/cloudflare-main.gpg -o /usr/share/keyrings/cloudflare-main.gpg
    echo 'deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared any main' > /etc/apt/sources.list.d/cloudflared.list
    apt-get update && apt-get install -y cloudflared
  fi
  if systemctl cat cloudflared >/dev/null 2>&1; then
    echo "ℹ️  O serviço cloudflared já existe. Para trocar o token: sudo cloudflared service uninstall && rode este script de novo."
  else
    cloudflared service install "$TOKEN_TUNEL"
  fi
else
  echo "ℹ️  Sem token: pulei o túnel. Crie o túnel na Cloudflare (video/LEIAME.md, passo 3) e rode:"
  echo "    sudo bash video/instalar_video.sh <TOKEN_DO_TUNEL>"
fi

echo "=== [5/5] Conferindo ==="
sleep 4
ok(){ echo "  ✅ $1"; }; falha(){ echo "  ❌ $1"; }
systemctl is-active --quiet britago-go2rtc && ok "go2rtc rodando" || falha "go2rtc parado: journalctl -u britago-go2rtc -n 50"
systemctl is-active --quiet britago-video-filtro && ok "filtro rodando" || falha "filtro parado: journalctl -u britago-video-filtro -n 50"
[ "$(curl -s --max-time 5 http://127.0.0.1:${PORTA_FILTRO}/saude)" = "ok" ] && ok "filtro responde em 127.0.0.1:${PORTA_FILTRO}" || falha "filtro não respondeu"
[ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:${PORTA_FILTRO}/api/streams")" = "404" ] && ok "API do go2rtc bloqueada para fora" || falha "API do go2rtc NÃO está bloqueada"
STREAMS="$(curl -s --max-time 5 "http://127.0.0.1:${PORTA_GO2RTC}/api/streams" || true)"
[[ "$STREAMS" == *"\"${NOME_STREAM}\""* ]] && ok "stream '${NOME_STREAM}' cadastrado" || falha "stream não aparece no go2rtc"
if [ -n "$TOKEN_TUNEL" ]; then systemctl is-active --quiet cloudflared && ok "túnel da Cloudflare rodando" || falha "túnel parado: journalctl -u cloudflared -n 50"; fi
echo ""
echo "Teste final, de qualquer lugar: https://<seu-endereco-do-tunel>/saude deve responder 'ok'."
