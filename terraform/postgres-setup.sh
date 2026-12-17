#!/bin/bash
set -euo pipefail

DB_PASSWORD="${postgres_password}"

export DEBIAN_FRONTEND=noninteractive

apt-get update
apt-get install -y postgresql postgresql-contrib

systemctl enable postgresql
systemctl start postgresql

PG_CONF=$(find /etc/postgresql -name postgresql.conf | head -n 1)
HBA_CONF=$(find /etc/postgresql -name pg_hba.conf | head -n 1)

sed -i "s/#listen_addresses = 'localhost'/listen_addresses = '*'/" "$PG_CONF"

echo "host campus app_rw 10.139.0.0/16 scram-sha-256" >> "$HBA_CONF"

sudo -u postgres psql <<SQL
CREATE ROLE app_rw WITH LOGIN PASSWORD '${postgres_password}';
CREATE DATABASE campus OWNER app_rw;
SQL

systemctl restart postgresql

echo "PostgreSQL setup completed"
