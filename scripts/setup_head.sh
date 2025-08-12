#!/bin/bash

# Usage: sudo ./setup_head.sh <HOSTNAME> <STATIC_IP>
# Example: sudo ./setup_head.sh headnode 192.168.8.100

set -euo pipefail

#################### CONFIGURATION ####################
CLUSTER_SUBNET="192.168.8"
GATEWAY="$CLUSTER_SUBNET.1"
DNS_SERVERS="8.8.8.8,1.1.1.1"
NETPLAN_FILE="/etc/netplan/01-hpc.yaml"
SHARED_DIR="/shared"
MUNGE_KEY="/etc/munge/munge.key"
SLURM_CONF="/etc/slurm-llnl/slurm.conf"
# List your compute node hostnames or IPs here for SSH key setup and /etc/hosts sync
NODES=("node1" "node2")
#######################################################

# === Root Check ===
if [[ $EUID -ne 0 ]]; then
  echo "❌ Please run this script as root."
  exit 1
fi

if [[ $# -ne 2 ]]; then
  echo "Usage: $0 <HOSTNAME> <STATIC_IP>"
  exit 1
fi

HOSTNAME=$1
STATIC_IP=$2

NET_INTERFACE=$(ip -o -4 route show to default | awk '{print $5}')

echo "📛 Setting hostname to $HOSTNAME..."
hostnamectl set-hostname "$HOSTNAME"

echo "🌐 Setting static IP $STATIC_IP on $NET_INTERFACE..."
cat > "$NETPLAN_FILE" <<EOF
network:
  version: 2
  ethernets:
    $NET_INTERFACE:
      dhcp4: no
      addresses: [$STATIC_IP/24]
      gateway4: $GATEWAY
      nameservers:
        addresses: [$DNS_SERVERS]
EOF

netplan apply

# Add head node entry
# Remove any existing line with the same IP or hostname
sed -i "/\b$STATIC_IP\b/d" /etc/hosts
sed -i "/\b$HOSTNAME\b/d" /etc/hosts

# Add the new entry
echo "$STATIC_IP $HOSTNAME" >> /etc/hosts



echo "🔧 Installing essential packages..."
apt update
apt install -y openssh-server nfs-kernel-server munge slurm-wlm

echo "📁 Setting up shared directory $SHARED_DIR..."
mkdir -p "$SHARED_DIR"
chown nobody:nogroup "$SHARED_DIR"
chmod 777 "$SHARED_DIR"

# Setup NFS export
if ! grep -q "$SHARED_DIR" /etc/exports; then
  echo "$SHARED_DIR *(rw,sync,no_root_squash)" >> /etc/exports
fi

exportfs -a
systemctl enable nfs-kernel-server
systemctl restart nfs-kernel-server

echo "🛡️ Setting up munge..."

if [[ ! -f $MUNGE_KEY ]]; then
  create-munge-key
fi

chown munge: $MUNGE_KEY
chmod 400 $MUNGE_KEY

systemctl enable munge
systemctl start munge

echo "📋 Setting up Slurm configuration..."

mkdir -p /etc/slurm-llnl

# Simple example slurm.conf - customize as needed!
cat > $SLURM_CONF <<EOF
# Example Slurm config
ControlMachine=$HOSTNAME
# Define cluster nodes
NodeName=${NODES[*]} CPUs=2 State=UNKNOWN
PartitionName=debug Nodes=${NODES[*]} Default=YES MaxTime=INFINITE State=UP
EOF

chown root:root $SLURM_CONF
chmod 644 $SLURM_CONF

echo "🚀 Starting slurmctld service..."
systemctl enable slurmctld
systemctl start slurmctld

echo "🔐 Setting up passwordless SSH access to nodes..."

# Generate SSH key if missing
if [[ ! -f "/root/.ssh/id_rsa" ]]; then
  ssh-keygen -t rsa -N "" -f "/root/.ssh/id_rsa"
fi

for NODE in "${NODES[@]}"; do
  ssh-copy-id -i "/root/.ssh/id_rsa.pub" root@"$NODE"
done

echo "✅ Head node setup complete. Please run the node setup scripts on compute nodes."