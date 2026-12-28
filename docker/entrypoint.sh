#!/usr/bin/env bash
# Startup entrypoint script for BirdNET-Pi / AvianVisitors Docker container
set -e

echo "Starting BirdNET-Pi / AvianVisitors container..."

# Set global environment variables
export my_dir=/home/birdnet/BirdNET-Pi
export USER=birdnet
export HOME=/home/birdnet

# Clean stale supervisor socket/pidfile left behind by a previous container run
rm -f /var/run/supervisor.sock /var/run/supervisord.pid

# Create logs directory on the host/mount
mkdir -p /data/logs
chown -R birdnet:birdnet /data/logs

# 1. Initialize birdnet.conf if not present
if [ ! -f /data/birdnet.conf ]; then
  echo "Initializing default birdnet.conf in /data..."
  mkdir -p /etc/birdnet
  export LATITUDE=${LATITUDE:-60.1699}
  export LONGITUDE=${LONGITUDE:-24.9384}
  
  # Run the upstream config installer
  cd /home/birdnet/BirdNET-Pi/scripts
  bash install_config.sh
  
  # Move the generated config to /data
  mv /home/birdnet/BirdNET-Pi/birdnet.conf /data/birdnet.conf
fi

# Ensure /etc/birdnet exists and link configuration
mkdir -p /etc/birdnet
ln -sf /data/birdnet.conf /etc/birdnet/birdnet.conf
chown -R birdnet:birdnet /etc/birdnet

# Source configuration
source /etc/birdnet/birdnet.conf

# Configure Icecast
if [ -f /etc/icecast2/icecast.xml ]; then
  echo "Configuring Icecast..."
  sed -i 's/>admin</>birdnet</g' /etc/icecast2/icecast.xml
  for p in "source-" "relay-" "admin-" "master-" ""; do
    sed -i "s/<${p}password>.*<\/${p}password>/<${p}password>${ICE_PWD:-birdnetpi}<\/${p}password>/g" /etc/icecast2/icecast.xml
  done
  sed -i 's|<!-- <bind-address>.*|<bind-address>127.0.0.1</bind-address>|;s|<!-- <shoutcast-mount>.*|<shoutcast-mount>/stream</shoutcast-mount>|' /etc/icecast2/icecast.xml
  
  # Ensure permissions for birdnet user
  chown -R birdnet:birdnet /etc/icecast2
  mkdir -p /var/log/icecast2
  chown -R birdnet:birdnet /var/log/icecast2
fi

# 2. Initialize database if not present
if [ ! -f /data/birds.db ]; then
  echo "Initializing birds.db in /data..."
  export USER=birdnet
  export HOME=/home/birdnet
  export BIRDNET_USER=birdnet
  
  cd /home/birdnet/BirdNET-Pi/scripts
  rm -f /home/birdnet/BirdNET-Pi/scripts/birds.db
  bash createdb.sh
  
  # Move the database to /data
  mv /home/birdnet/BirdNET-Pi/scripts/birds.db /data/birds.db
fi

# Link database back to scripts directory
ln -sf /data/birds.db /home/birdnet/BirdNET-Pi/scripts/birds.db
chown birdnet:birdnet /data/birds.db
chmod 664 /data/birds.db

# Symlink all codebase scripts to /usr/local/bin/ (matches install_services.sh behavior)
ln -sf /home/birdnet/BirdNET-Pi/scripts/* /usr/local/bin/

# 3. Setup BirdSongs directories
mkdir -p /data/BirdSongs/StreamData
mkdir -p /data/BirdSongs/Processed
mkdir -p /data/BirdSongs/Extracted
chown -R birdnet:birdnet /data/BirdSongs

# Symlink BirdSongs to birdnet user home directory
ln -sf /data/BirdSongs /home/birdnet/BirdSongs
chown -h birdnet:birdnet /home/birdnet/BirdSongs

# 4. Setup web root structures and links in Extracted directory
export my_dir=/home/birdnet/BirdNET-Pi
export USER=birdnet
export EXTRACTED=/data/BirdSongs/Extracted
export PROCESSED=/data/BirdSongs/Processed
export RECS_DIR=/data/BirdSongs

mkdir -p $EXTRACTED/By_Date
mkdir -p $EXTRACTED/Charts
mkdir -p $PROCESSED
mkdir -p $RECS_DIR/StreamData

# Keep live spectrogram PNG in StreamData (tmpfs) to avoid writing to SD card every 15s
if [ -e "${EXTRACTED}/spectrogram.png" ] && [ ! -L "${EXTRACTED}/spectrogram.png" ]; then
  rm -f "${EXTRACTED}/spectrogram.png"
fi
ln -sf "${RECS_DIR}/StreamData/spectrogram.png" "${EXTRACTED}/spectrogram.png"

# Sync /etc/timezone and /etc/localtime (update_caddyfile.sh requires regular files matching byte-for-byte)
TZ_NAME="${TZ:-}"
if [ -z "$TZ_NAME" ] && [ -f /etc/timezone ]; then
  TZ_NAME=$(tr -d '[:space:]' < /etc/timezone)
fi
if [ -z "$TZ_NAME" ] || [ ! -f "/usr/share/zoneinfo/$TZ_NAME" ]; then
  TZ_NAME="UTC"
fi
rm -f /etc/timezone /etc/localtime
printf '%s\n' "$TZ_NAME" > /etc/timezone
chmod 0644 /etc/timezone
cp "/usr/share/zoneinfo/$TZ_NAME" /etc/localtime

# Install AvianVisitors control helpers and runtime state (matches install_avian_controls() without systemd-tmpfiles)
while read -r source target; do
  [ -f "${my_dir}/scripts/${source}" ] || continue
  install -o root -g root -m 0755 \
    "${my_dir}/scripts/${source}" "/usr/local/sbin/${target}"
done <<'EOF'
admin_control.sh avian-admin-control
archive_control.sh avian-archive-control
maintenance_control.sh avian-maintenance-control
update_birdnet.sh avian-update-control
reinstall_services.sh avian-service-refresh
security_refresh.sh avian-security-refresh
generation_runtime_control.sh avian-generation-runtime
link_webroot.sh avian-link-webroot
update_caddyfile.sh avian-caddy-refresh
educators_control.sh avian-educators
EOF

# Allow /data/birdnet.conf as a valid config target in Docker without modifying upstream scripts
sed -i 's#"\$repo_dir/birdnet.conf"|/etc/birdnet/birdnet.conf)#"$repo_dir/birdnet.conf"|/etc/birdnet/birdnet.conf|/data/birdnet.conf)#' /usr/local/sbin/avian-admin-control

install -o root -g root -m 0755 \
  "${my_dir}/avian/scripts/bundle_manager.py" /usr/local/sbin/avian-bundle-control
install -o root -g root -m 0755 \
  "${my_dir}/scripts/avian-bundle" /usr/local/bin/avian-bundle
install -d -o root -g root -m 0755 /usr/share/avian-visitors/bundles
install -o root -g root -m 0644 \
  "${my_dir}/avian/bundles/catalog-v1.json" \
  /usr/share/avian-visitors/bundles/catalog-v1.json
install -o root -g root -m 0644 \
  "${my_dir}/avian/scripts/bundle_species.py" \
  /usr/share/avian-visitors/bundles/bundle_species.py

station_gid=$(id -g "$USER")
install -d -o root -g root -m 0755 /run/lock
for coordination_lock in \
  /run/lock/avian-generation.lock /run/lock/avian-bundle-export.lock; do
  if [ ! -e "$coordination_lock" ] && [ ! -L "$coordination_lock" ]; then
    install -o root -g "$station_gid" -m 0660 /dev/null "$coordination_lock"
  fi
done

install -d -o root -g root -m 0755 /var/lib/avian-visitors
if [ ! -e /var/lib/avian-visitors/admin-auth.lock ] && [ ! -L /var/lib/avian-visitors/admin-auth.lock ]; then
  install -o root -g root -m 0600 /dev/null /var/lib/avian-visitors/admin-auth.lock
fi
if [ ! -e /var/lib/avian-visitors/educators.lock ] && [ ! -L /var/lib/avian-visitors/educators.lock ]; then
  install -o root -g caddy -m 0660 /dev/null /var/lib/avian-visitors/educators.lock
fi

# Configure and initialize bundles
env -i LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin \
  /usr/local/sbin/avian-bundle-control configure-station \
  --user "$USER" --root "$my_dir" --json
env -i HOME=/root LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin \
  /usr/local/sbin/avian-bundle-control initialize --json
[ -f /var/lib/avian-visitors/bundles-v1.enabled ] || \
  install -o root -g root -m 0644 /dev/null /var/lib/avian-visitors/bundles-v1.enabled

# Provision included-art.revision (64 lowercase hex + newline = 65 bytes, root:$station_gid 0660)
# Required by avian/api/bundle-runtime.php for /avian/api/bundle-assets.php and /avian/api/cutout.php
chmod 0644 "${my_dir}/avian/frontend/dims.json" "${my_dir}/avian/frontend/masks.json"
art_revision_state=/var/lib/avian-visitors/included-art.revision
art_rev=$(cat "${my_dir}/avian/frontend/dims.json" "${my_dir}/avian/frontend/masks.json" | sha256sum | awk '{print $1}')
if [ ! -f "$art_revision_state" ] || [ -L "$art_revision_state" ] || [ "$(cat "$art_revision_state" 2>/dev/null || true)" != "$art_rev" ]; then
  rm -f "$art_revision_state"
  install -o root -g "$station_gid" -m 0660 /dev/null "$art_revision_state"
  printf '%s\n' "$art_rev" > "$art_revision_state"
fi
install -d -o "$USER" -g "$USER" -m 0755 /var/lib/avian-visitors/image-cache

# Initialize admin auth state before rendering the Caddyfile
/usr/local/sbin/avian-admin-control auth-state-init

# Recreate symlinks for files expected by the dynamic PHP UI
ln -fs $my_dir/exclude_species_list.txt $my_dir/scripts/
ln -fs $my_dir/confirmed_species_list.txt $my_dir/scripts/
ln -fs $my_dir/include_species_list.txt $my_dir/scripts/
ln -fs $my_dir/whitelist_species_list.txt $my_dir/scripts/
ln -fs $my_dir/homepage/* ${EXTRACTED}/

/usr/local/sbin/avian-link-webroot "$my_dir" "$EXTRACTED" "$USER"

ln -fs $my_dir/model/labels.txt ${my_dir}/scripts/
ln -fs $my_dir/scripts ${EXTRACTED}/
ln -fs $my_dir/scripts/play.php ${EXTRACTED}/
ln -fs $my_dir/scripts/spectrogram.php ${EXTRACTED}/
ln -fs $my_dir/scripts/overview.php ${EXTRACTED}/
ln -fs $my_dir/scripts/stats.php ${EXTRACTED}/
ln -fs $my_dir/scripts/todays_detections.php ${EXTRACTED}/
ln -fs $my_dir/scripts/history.php ${EXTRACTED}/
ln -fs $my_dir/scripts/weekly_report.php ${EXTRACTED}/

# Ensure data directory permissions are correct (/home/birdnet/BirdNET-Pi is owned via COPY --chown)
chown -R birdnet:birdnet /data

# 5. Build/Configure Caddyfile using the project's own update_caddyfile.sh script
echo "Configuring Caddyfile..."
# Make sure PHP-FPM socket directory exists and is usable by both birdnet and caddy pools
mkdir -p /run/php
chown root:root /run/php
chmod 0755 /run/php

# Find installed PHP-FPM binary
PHP_FPM_BIN=$(ls /usr/sbin/php-fpm* /usr/sbin/php*-fpm 2>/dev/null | head -n1)
if [ -z "$PHP_FPM_BIN" ]; then
  echo "ERROR: PHP-FPM binary not found!"
  exit 1
fi
echo "Using PHP-FPM binary: $PHP_FPM_BIN"
# Create generic symlink for supervisord
ln -sf "$PHP_FPM_BIN" /usr/local/bin/php-fpm

# Clean any stale PHP-FPM sockets/pidfiles before starting temporary php-fpm
rm -f /run/php/php*.sock /run/php/avian-bundle-export-*.sock /run/php/php*.pid

# Start PHP-FPM temporarily so update_caddyfile.sh can detect the socket path
/usr/local/bin/php-fpm -D

# Wait briefly for both PHP-FPM sockets to appear before running update_caddyfile.sh
for _ in $(seq 1 50); do
  if compgen -G '/run/php/php*-fpm.sock' >/dev/null && compgen -G '/run/php/avian-bundle-export-*.sock' >/dev/null; then
    break
  fi
  sleep 0.1
done

# Run the update_caddyfile.sh script as root (it internally runs caddy validate/format)
bash /home/birdnet/BirdNET-Pi/scripts/update_caddyfile.sh

# Stop the temporary php-fpm daemon
pkill -f php-fpm || true
rm -f /run/php/php*.sock /run/php/avian-bundle-export-*.sock /run/php/php*.pid
sleep 1

# 6. Check if a custom command was passed to the container
if [ "$#" -gt 0 ]; then
  echo "Running custom command: $*"
  # Set user home context and run as birdnet if running a test or python script
  if [ "$1" = "pytest" ] || [[ "$1" == *"python"* ]]; then
    exec sudo -E -u birdnet HOME=/home/birdnet PATH=$PATH "$@"
  else
    exec "$@"
  fi
fi

# 7. Enable/disable dynamic background removal (rembg)
if [ "$ENABLE_REMBG" = "true" ]; then
  echo "Enabling dynamic background removal (rembg)..."
  ln -sf /usr/local/bin/rembg /usr/local/bin/rembg-cli
else
  rm -f /usr/local/bin/rembg-cli
fi

# 8. Start supervisord to launch and monitor all background processes
echo "Launching supervisor..."
exec supervisord -c /etc/supervisor/supervisord.conf

