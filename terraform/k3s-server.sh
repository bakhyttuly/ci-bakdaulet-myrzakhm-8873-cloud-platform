#!/bin/bash
set -euo pipefail

K3S_TOKEN="${k3s_token}"

curl -sfL https://get.k3s.io | sh -s - server \
  --token "$K3S_TOKEN" \
  --write-kubeconfig-mode 600

unset K3S_TOKEN

until sudo k3s kubectl get nodes; do
  sleep 10
done

echo "k3s server installation completed"
