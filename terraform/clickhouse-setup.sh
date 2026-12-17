#!/bin/bash
set -euo pipefail

CLICKHOUSE_PASSWORD="${clickhouse_password}"

export DEBIAN_FRONTEND=noninteractive

apt-get update
apt-get install -y apt-transport-https ca-certificates curl gnupg

curl -fsSL \
  'https://packages.clickhouse.com/rpm/lts/repodata/repomd.xml.key' \
  | gpg --dearmor -o /usr/share/keyrings/clickhouse-keyring.gpg

ARCH=$(dpkg --print-architecture)

echo "deb [signed-by=/usr/share/keyrings/clickhouse-keyring.gpg arch=$${ARCH}] https://packages.clickhouse.com/deb stable main" \
  > /etc/apt/sources.list.d/clickhouse.list

apt-get update
apt-get install -y clickhouse-server clickhouse-client

mkdir -p /etc/clickhouse-server/config.d
mkdir -p /etc/clickhouse-server/users.d

cat > /etc/clickhouse-server/config.d/listen.xml <<'EOF'
<clickhouse>
    <listen_host>0.0.0.0</listen_host>
</clickhouse>
EOF

cat > /etc/clickhouse-server/users.d/app-user.xml <<EOF
<clickhouse>
    <users>
        <app_rw>
            <password>$${CLICKHOUSE_PASSWORD}</password>
            <networks>
                <ip>10.139.0.0/16</ip>
            </networks>
            <profile>default</profile>
            <quota>default</quota>
            <access_management>1</access_management>
        </app_rw>
    </users>
</clickhouse>
EOF

systemctl enable clickhouse-server
systemctl restart clickhouse-server

until clickhouse-client --user app_rw \
  --password "$CLICKHOUSE_PASSWORD" \
  --query "SELECT 1"; do
  sleep 5
done

clickhouse-client --user app_rw \
  --password "$CLICKHOUSE_PASSWORD" \
  --query "CREATE DATABASE IF NOT EXISTS campus"

echo "ClickHouse setup completed"
