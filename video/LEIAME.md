# Vídeo ao vivo no painel

Leva o vídeo da câmera da boca do britador (UniFi Protect) até o painel
`britador-monitor`, com cerca de 1 s de atraso, sem abrir porta no firewall.

```
UNVR (RTSPS, rede interna) → go2rtc → filtro (Caddy) → Cloudflare Tunnel → painel
                              └─ tudo no Raspberry, escutando só em 127.0.0.1 ─┘
```

- **go2rtc** lê o stream da câmera e entrega ao navegador por WebSocket, sem
  reconverter o vídeo (quase não usa CPU).
- **Caddy** é um filtro: só deixa passar `/api/ws?src=britador`. A API do go2rtc
  aceita qualquer fonte de vídeo, inclusive executar comandos, e por isso nunca
  fica exposta.
- **cloudflared** publica o filtro num endereço HTTPS seu, sem IP público nem
  porta aberta na mineradora.

O detector (YOLO) não muda: continua lendo a câmera direto.

## 1. Atualizar o projeto

```bash
cd ~/britago-rasp        # pasta do projeto no Raspberry
git pull
```

## 2. Escolher a qualidade do vídeo (recomendado)

Cada pessoa assistindo usa o upload da internet da mineradora. Use o stream de
qualidade **baixa ou média** da câmera:

1. UniFi Protect → câmera **Britador Primário** → Configurações → **Avançado** → **RTSP**.
2. Ative **Baixa** (ou **Média**) e copie o link (`rtsps://10.1.3.200:7441/...`).
3. No `.env` do projeto:
   ```bash
   nano .env
   ```
   Acrescente:
   ```
   VIDEO_RTSP_URL=rtsps://10.1.3.200:7441/<token-copiado>?enableSrtp
   ```

Se não definir `VIDEO_RTSP_URL`, o script usa o mesmo `CAMERA_INDEX` do detector.

> O navegador toca **H.264**. Se a câmera estiver com “codificação avançada”
> (H.265) ligada no Protect, o vídeo pode não abrir em alguns navegadores;
> nesse caso o painel continua mostrando o frame do n8n.

## 3. Criar o túnel na Cloudflare

Na conta da Cloudflare onde está o domínio `igorgmmazo.com.br`:

1. **Zero Trust** → **Networks** → **Tunnels** → **Create a tunnel**.
2. Tipo **Cloudflared**, nome `britago-video` → **Save tunnel**.
3. Na tela de instalação, copie o **token**: é o texto longo depois de
   `cloudflared service install` (começa com `eyJ`). Não precisa rodar o comando
   que aparece lá; o script do passo 4 faz isso.
4. **Next** → aba **Public Hostname**:
   - **Subdomain:** `camera`
   - **Domain:** `igorgmmazo.com.br`
   - **Service:** `HTTP` → `localhost:1985`
5. **Save**.

O painel já procura o vídeo em `https://camera.igorgmmazo.com.br`. Se usar outro
endereço, troque em **Configurar → Câmera → Vídeo ao vivo** no painel.

> Guarde o token só no Raspberry. Ele dá acesso ao túnel; não mande por chat
> nem coloque no Git.

## 4. Instalar

```bash
sudo bash video/instalar_video.sh --pedir-token
```

Ele pede o token sem mostrar na tela (dá para colar a linha
`cloudflared service install eyJ...` inteira) e não deixa o token no histórico.
Do Windows, direto pelo Tailscale e sem aspas (o PowerShell 5.1 estraga aspas
passadas ao `ssh`):

```powershell
ssh -t igormazo@100.95.232.2 sudo bash britago-rasp/video/instalar_video.sh --pedir-token
```

No fim ele confere tudo e mostra ✅ ou ❌ em cada item:

- go2rtc rodando
- filtro rodando
- API do go2rtc bloqueada para fora
- stream `britador` cadastrado
- túnel da Cloudflare rodando

Pode rodar de novo a qualquer momento (por exemplo, depois de mudar o
`VIDEO_RTSP_URL`): ele só atualiza a configuração.

## 5. Testar

- De qualquer lugar: abra `https://camera.igorgmmazo.com.br/saude`, que deve
  mostrar `ok`.
- Abra o painel: o quadro **Boca do britador** passa a mostrar o vídeo
  “Ao vivo” em movimento.

## Problemas comuns

| O que aparece | O que fazer |
|---|---|
| `go2rtc parado` | `journalctl -u britago-go2rtc -n 50`: em geral é o link RTSP errado ou o RTSP desligado no Protect |
| `/saude` não abre de fora | `journalctl -u cloudflared -n 50` e confira o Public Hostname (passo 3.4) |
| Painel continua com o frame parado | Abra o painel com F12 → Console. Se aparecer erro de codec, desligue o H.265 na câmera |
| Vídeo travando | Use a qualidade **Baixa** no passo 2 |

## Restringir quem assiste (opcional)

O vídeo fica tão público quanto o painel. Para exigir login só no vídeo:
Cloudflare **Zero Trust → Access → Applications → Add an application →
Self-hosted**, domínio `camera.igorgmmazo.com.br`, e uma política com os e-mails
autorizados.

## Desinstalar

```bash
sudo systemctl disable --now britago-go2rtc britago-video-filtro
sudo cloudflared service uninstall
sudo rm -f /etc/systemd/system/britago-go2rtc.service /etc/systemd/system/britago-video-filtro.service
sudo rm -rf /etc/britago-video
```
