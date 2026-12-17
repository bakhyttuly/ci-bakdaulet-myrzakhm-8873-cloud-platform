#!/bin/bash
set -euo pipefail

SERVER_IP="${server_ip}"
K3S_TOKEN="${k3s_token}"

until curl -kfsS "https://$${SERVER_IP}:6443/ping"; do
  echo "Waiting for k3s server..."
  sleep 10
done

curl -sfL https://get.k3s.io | \
  K3S_URL="https://$${SERVER_IP}:6443" \
  K3S_TOKEN="$${K3S_TOKEN}" \
  sh -s - agent

unset K3S_TOKEN

echo "k3s worker installation completed"
