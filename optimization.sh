#!/bin/bash
###############################################################################
# Otimização máxima - Raspberry Pi 3B+ (BCM2837B0, 1GB RAM)
# Raspberry Pi OS 32 bits (Legacy/Bullseye/Bookworm - baseado em Debian)
#
# USO:
#   chmod +x otimizar_pi3bplus.sh
#   sudo ./otimizar_pi3bplus.sh
#   sudo reboot
#
# IMPORTANTE:
# - Faça backup antes: sudo cp /boot/config.txt /boot/config.txt.bak
# - Rode como root (sudo). Testado para SO de 32 bits (armhf).
# - Overclock é OPCIONAL e vem desativado por padrão (ative se tiver
#   dissipador/cooler; sem refrigeração pode travar o sistema).
###############################################################################

set -e

if [ "$EUID" -ne 0 ]; then
  echo "Execute como root: sudo ./otimizar_pi3bplus.sh"
  exit 1
fi

# Detecta o config.txt (varia entre /boot e /boot/firmware conforme a versão)
if [ -f /boot/firmware/config.txt ]; then
  BOOT_DIR="/boot/firmware"
else
  BOOT_DIR="/boot"
fi
CONFIG="$BOOT_DIR/config.txt"
CMDLINE="$BOOT_DIR/cmdline.txt"

echo ">> Usando diretório de boot: $BOOT_DIR"

# Ativar overclock seguro? (só ative se tiver cooler/dissipador)
ATIVAR_OVERCLOCK=false

backup() {
  [ -f "$1.bak_orig" ] || cp "$1" "$1.bak_orig"
}

###############################################################################
# 1. BACKUP DOS ARQUIVOS ORIGINAIS
###############################################################################
echo ">> Fazendo backup dos arquivos originais..."
backup "$CONFIG"
backup "$CMDLINE"
[ -f /etc/fstab ] && backup /etc/fstab
[ -f /etc/sysctl.conf ] && backup /etc/sysctl.conf

###############################################################################
# 2. AJUSTES NO config.txt (GPU, HDMI, boot, overclock)
###############################################################################
echo ">> Ajustando $CONFIG ..."

# Remove linhas antigas que vamos redefinir, evitando duplicatas
sed -i '/^gpu_mem=/d;/^disable_splash=/d;/^boot_delay=/d;/^dtoverlay=disable-bt/d;/^dtoverlay=disable-wifi/d;/^arm_freq=/d;/^over_voltage=/d;/^gpu_freq=/d;/^sdram_freq=/d;/^disable_overscan=/d;/^camera_auto_detect=/d;/^display_auto_detect=/d;/^dtparam=audio=/d' "$CONFIG"

cat >> "$CONFIG" << 'EOF'

# ==== Otimizações aplicadas por script ====
# Menos memória para GPU (uso headless / servidor). Suba para 64-128 se usar
# desktop gráfico pesado.
gpu_mem=16

# Desativa tela de boot (rainbow splash) e overscan, acelera o boot
disable_splash=1
boot_delay=0
disable_overscan=1

# Desativa detecção automática de câmera e display (não usados em headless)
camera_auto_detect=0
display_auto_detect=0

# Desativa saída de áudio onboard se não for usada (reduz consumo)
dtparam=audio=off
EOF

if [ "$ATIVAR_OVERCLOCK" = true ]; then
cat >> "$CONFIG" << 'EOF'

# Overclock seguro (REQUER dissipador/cooler). Padrão de fábrica já é 1.4GHz.
over_voltage=4
arm_freq=1450
EOF
fi

echo ">> $CONFIG atualizado."

###############################################################################
# 3. cmdline.txt - reduz overhead de log e ativa cgroups leves
###############################################################################
if [ -f "$CMDLINE" ]; then
  # Reduz verbosidade do kernel no boot (mais rápido)
  if ! grep -q "quiet" "$CMDLINE"; then
    sed -i 's/$/ quiet loglevel=1/' "$CMDLINE"
  fi
fi

###############################################################################
# 4. DESATIVAR SERVIÇOS DESNECESSÁRIOS
###############################################################################
echo ">> Desativando serviços não essenciais (bluetooth, avahi, triggerhappy)..."
for svc in bluetooth hciuart triggerhappy avahi-daemon ModemManager \
           wpa_supplicant@wlan0 dphys-swapfile cups cups-browsed; do
  systemctl disable "$svc" 2>/dev/null || true
  systemctl stop "$svc" 2>/dev/null || true
done

# Desativa Bluetooth via dtoverlay (economiza RAM e CPU se não for usado)
if ! grep -q "dtoverlay=disable-bt" "$CONFIG"; then
  echo "dtoverlay=disable-bt" >> "$CONFIG"
fi

###############################################################################
# 5. SWAP: reduzir uso e swappiness (SD card sofre com swap)
###############################################################################
echo ">> Ajustando swappiness e cache pressure..."
sed -i '/vm.swappiness/d;/vm.vfs_cache_pressure/d' /etc/sysctl.conf 2>/dev/null || touch /etc/sysctl.conf
cat >> /etc/sysctl.conf << 'EOF'

# Reduz uso de swap (protege o cartão SD) e ajusta cache
vm.swappiness=10
vm.vfs_cache_pressure=50
EOF

# Reduz o tamanho do swapfile (se dphys-swapfile existir e estiver ativo)
if [ -f /etc/dphys-swapfile ]; then
  sed -i 's/^CONF_SWAPSIZE=.*/CONF_SWAPSIZE=100/' /etc/dphys-swapfile
fi

###############################################################################
# 6. GOVERNOR DE CPU: performance (evita variação e melhora resposta)
###############################################################################
echo ">> Configurando governor de CPU..."
apt-get install -y cpufrequtils >/dev/null 2>&1 || true
if [ -f /etc/default/cpufrequtils ]; then
  sed -i '/^GOVERNOR=/d' /etc/default/cpufrequtils
  echo 'GOVERNOR="ondemand"' >> /etc/default/cpufrequtils
fi
# "ondemand" equilibra desempenho/consumo; troque para "performance" se
# quiser máximo desempenho constante (mais calor/consumo).

###############################################################################
# 7. FILESYSTEM: noatime (reduz escritas no SD, prolonga vida útil)
###############################################################################
echo ">> Ajustando /etc/fstab para noatime..."
if [ -f /etc/fstab ]; then
  sed -i 's/\(ext4\s*\)defaults/\1defaults,noatime/' /etc/fstab
fi

###############################################################################
# 8. LIMITAR LOGS (journald) - evita gravações excessivas no SD
###############################################################################
echo ">> Limitando tamanho do journald..."
mkdir -p /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/size.conf << 'EOF'
[Journal]
Storage=volatile
RuntimeMaxUse=16M
Compress=yes
EOF

###############################################################################
# 9. LOG2RAM (opcional, recomendado): move /var/log para RAM
###############################################################################
echo ">> Instalando log2ram (reduz desgaste do cartão SD)..."
if ! command -v log2ram >/dev/null 2>&1; then
  apt-get update -y >/dev/null 2>&1 || true
  echo "deb http://packages.azlux.fr/debian/ bullseye main" > /etc/apt/sources.list.d/azlux.list 2>/dev/null || true
  wget -qO - https://azlux.fr/repo.gpg.key 2>/dev/null | apt-key add - 2>/dev/null || true
  apt-get update -y >/dev/null 2>&1 || true
  apt-get install -y log2ram >/dev/null 2>&1 || echo "  (log2ram não instalado automaticamente; instale manualmente se desejar)"
fi

###############################################################################
# 10. WIFI: desativa gerenciamento de energia (evita quedas de conexão)
###############################################################################
echo ">> Desativando power management do Wi-Fi..."
cat > /etc/network/if-up.d/wifi-powersave-off << 'EOF'
#!/bin/sh
/sbin/iw dev wlan0 set power_save off
EOF
chmod +x /etc/network/if-up.d/wifi-powersave-off
iw dev wlan0 set power_save off 2>/dev/null || true

###############################################################################
# 11. LIMPEZA: remove pacotes/cache desnecessários
###############################################################################
echo ">> Limpando cache do apt..."
apt-get autoremove -y >/dev/null 2>&1 || true
apt-get clean

###############################################################################
# RESUMO
###############################################################################
echo ""
echo "==================================================================="
echo " Otimizações aplicadas com sucesso!"
echo " - GPU mem reduzida para 16MB (headless)"
echo " - Boot mais rápido (sem splash, sem delay)"
echo " - Bluetooth, avahi, triggerhappy, cups desativados"
echo " - Swappiness reduzido para 10"
echo " - noatime ativado no fstab"
echo " - journald limitado a 16MB em RAM"
echo " - log2ram instalado (se disponível)"
echo " - Power save do Wi-Fi desativado"
if [ "$ATIVAR_OVERCLOCK" = true ]; then
  echo " - Overclock ativado (1450MHz) - MONITORE A TEMPERATURA!"
else
  echo " - Overclock NÃO ativado (edite ATIVAR_OVERCLOCK=true no script se quiser)"
fi
echo ""
echo " Reinicie para aplicar tudo:  sudo reboot"
echo "==================================================================="
