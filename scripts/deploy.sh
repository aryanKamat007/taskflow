
#!/usr/bin/env bash
set -Eeuo pipefail

# Usage: deploy.sh <extracted-package-directory> <commit-sha>

PACKAGE_DIR="${1:?Package directory is required}"
COMMIT_SHA="${2:?Commit SHA is required}"

# Only accept a Git commit SHA (40 hexadecimal characters).
if [[ ! "$COMMIT_SHA" =~ ^[a-fA-F0-9]{40}$ ]]; then
    echo "ERROR: Invalid commit SHA."
    exit 1
fi

APP_DIR="/var/www/taskflow"
RELEASES_DIR="$APP_DIR/releases"
RELEASE_DIR="$RELEASES_DIR/$COMMIT_SHA"
CURRENT_LINK="$APP_DIR/current"
NEXT_LINK="$APP_DIR/current.next"
ROLLBACK_LINK="$APP_DIR/current.rollback"

# Resolve the previous release only if current is a valid symlink.
PREVIOUS_RELEASE=""

if [[ -L "$CURRENT_LINK" ]]; then
    PREVIOUS_RELEASE="$(readlink -f "$CURRENT_LINK" 2>/dev/null || true)"
fi

echo "Starting TaskFlow deployment: $COMMIT_SHA"

# Validate deployment package.
if [[ ! -f "$PACKAGE_DIR/server/package.json" ||
      ! -f "$PACKAGE_DIR/server/package-lock.json" ||
      ! -f "$PACKAGE_DIR/server/src/server.js" ||
      ! -f "$PACKAGE_DIR/client/dist/index.html" ]]; then
    echo "ERROR: Deployment package is incomplete."
    exit 1
fi

# Prepare release directory.
mkdir -p "$RELEASES_DIR"
rm -rf "$RELEASE_DIR"
mkdir -p "$RELEASE_DIR"

cp -a "$PACKAGE_DIR/client" "$RELEASE_DIR/"
cp -a "$PACKAGE_DIR/server" "$RELEASE_DIR/"

# Validate copied release.
if [[ ! -f "$RELEASE_DIR/server/src/server.js" ||
      ! -f "$RELEASE_DIR/client/dist/index.html" ]]; then
    echo "ERROR: Release contents are incomplete."
    exit 1
fi

chown -R ubuntu:ubuntu "$RELEASE_DIR"

# Install production dependencies.
echo "Installing backend dependencies..."

runuser -u ubuntu -- npm ci \
    --omit=dev \
    --prefix "$RELEASE_DIR/server"

# Configure systemd.
cat > /etc/systemd/system/taskflow.service <<'EOF'
[Unit]
Description=TaskFlow Node.js Backend
After=network.target

[Service]
Type=simple
User=ubuntu
WorkingDirectory=/var/www/taskflow/current/server
EnvironmentFile=/etc/taskflow/taskflow.env
ExecStart=/usr/bin/node src/server.js
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

# Configure Nginx.
cat > /etc/nginx/sites-available/taskflow <<'EOF'
server {
    listen 80;
    listen [::]:80;

    server_name _;

    root /var/www/taskflow/current/client/dist;
    index index.html;

    location / {
        try_files $uri $uri/ /index.html;
    }

    location /api/ {
        proxy_pass http://127.0.0.1:5000;
        proxy_http_version 1.1;

        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }
}
EOF

ln -sfn /etc/nginx/sites-available/taskflow \
    /etc/nginx/sites-enabled/taskflow

rm -f /etc/nginx/sites-enabled/default

# Validate configurations before switching releases.
systemctl daemon-reload
nginx -t

# Rollback helper.
rollback() {
    echo "ERROR: Deployment failed. Attempting rollback..."

    if [[ -n "$PREVIOUS_RELEASE" &&
          -d "$PREVIOUS_RELEASE" ]]; then

        rm -f "$ROLLBACK_LINK"
        ln -s "$PREVIOUS_RELEASE" "$ROLLBACK_LINK"
        mv -Tf "$ROLLBACK_LINK" "$CURRENT_LINK"

        systemctl restart taskflow || true
        systemctl reload nginx || true

        echo "Rollback completed: $PREVIOUS_RELEASE"
    else
        echo "No previous release available."
        systemctl stop taskflow || true
    fi
}

# Enable application service.
systemctl enable taskflow

# Switch active release safely.
rm -f "$NEXT_LINK"
ln -s "$RELEASE_DIR" "$NEXT_LINK"
mv -Tf "$NEXT_LINK" "$CURRENT_LINK"

# Verify active release.
ACTIVE_RELEASE="$(readlink -f "$CURRENT_LINK" 2>/dev/null || true)"

if [[ "$ACTIVE_RELEASE" != "$RELEASE_DIR" ]]; then
    echo "ERROR: Active release symlink is incorrect."
    rollback
    exit 1
fi

echo "Active release: $ACTIVE_RELEASE"

# Restart backend.
if ! systemctl restart taskflow; then
    rollback
    exit 1
fi

# Reload Nginx.
if ! systemctl reload nginx; then
    rollback
    exit 1
fi

# Verify backend health.
echo "Checking application health..."

HEALTHY=false

for ((attempt=1; attempt<=30; attempt++)); do
    if curl --fail --silent \
        http://127.0.0.1:5000/api/v1/health >/dev/null; then
        HEALTHY=true
        break
    fi

    echo "Waiting for backend... ($attempt/30)"
    sleep 5
done

if [[ "$HEALTHY" != "true" ]]; then
    echo "ERROR: Backend health check failed."

    journalctl -u taskflow -n 30 --no-pager || true

    rollback
    exit 1
fi

echo "TaskFlow deployment successful: $COMMIT_SHA"
