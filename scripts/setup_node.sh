#!/bin/bash
# Usage: sudo ./setup_node.sh <HOSTNAME> <STATIC_IP>
# Example: sudo ./setup_node.sh node3 192.168.8.103

set -euo pipefail

#################### CONFIGURATION ####################
HEAD="192.168.8.100"
CLUSTER_SUBNET="192.168.8"
GATEWAY="$CLUSTER_SUBNET.1"
DNS_SERVERS="8.8.8.8,1.1.1.1"
NETPLAN_FILE="/etc/netplan/01-hpc.yaml"
SHARED_DIR="/shared"
MUNGE_KEY="/etc/munge/munge.key"
# SLURM_CONF will be set dynamically based on detected installation
#######################################################

# === Root Check ===
if [[ $EUID -ne 0 ]]; then
    echo "❌ Please run this script as root."
    exit 1
fi

# === Args Check ===
if [[ $# -ne 2 ]]; then
    echo "Usage: $0 <HOSTNAME> <STATIC_IP>"
    exit 1
fi

HOSTNAME=$1
STATIC_IP=$2

# === Get Default Network Interface ===
NET_INTERFACE=$(ip -o -4 route show to default | awk '{print $5}' | head -1)

if [[ -z "$NET_INTERFACE" ]]; then
    echo "❌ Could not determine default network interface"
    exit 1
fi

echo "🔍 Using network interface: $NET_INTERFACE"

# === Set Hostname ===
echo "📛 Setting hostname to $HOSTNAME..."
hostnamectl set-hostname "$HOSTNAME"

# === Configure Static IP ===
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

# Wait for network to be ready
echo "⏳ Waiting for network configuration to apply..."
sleep 5

# === Update /etc/hosts Locally ===
echo "📘 Updating /etc/hosts..."
sed -i "/^$CLUSTER_SUBNET/d" /etc/hosts
echo "$STATIC_IP $HOSTNAME" >> /etc/hosts

# === Test connectivity to head node ===
echo "🔍 Testing connectivity to head node..."
if ! ping -c 3 $HEAD &>/dev/null; then
    echo "❌ Cannot reach head node at $HEAD. Please check network configuration."
    exit 1
fi

# === Setup SSH key before any SSH operations ===
echo "🔐 Setting up SSH key..."
mkdir -p "/root/.ssh"
chmod 700 "/root/.ssh"

# Generate SSH key if missing
if [[ ! -f "/root/.ssh/id_rsa" ]]; then
    echo "Generating SSH key for root..."
    ssh-keygen -t rsa -N "" -f "/root/.ssh/id_rsa"
fi

# Remove any existing host key for head node to avoid conflicts
ssh-keygen -R "$HEAD" &>/dev/null || true

# Add head node to known hosts to avoid interactive prompts
ssh-keyscan -H "$HEAD" >> "/root/.ssh/known_hosts" 2>/dev/null || true

# === Test SSH connectivity (with password if needed) ===
echo "🔍 Testing SSH connectivity to head node..."
echo "Note: You may need to enter the root password for the head node"

# Try to connect and run a simple command
if ! ssh -o ConnectTimeout=10 -o StrictHostKeyChecking=no root@$HEAD "echo 'SSH connection successful'" 2>/dev/null; then
    echo "❌ Cannot SSH to head node. Please ensure:"
    echo "   1. SSH service is running on head node"
    echo "   2. Root SSH access is enabled on head node"
    echo "   3. You have the root password for head node"
    exit 1
fi

# === Sync /etc/hosts with Head Node ===
echo "📤 Sending $HOSTNAME entry to head node..."
ssh -o StrictHostKeyChecking=no root@$HEAD "sed -i '/$STATIC_IP/d' /etc/hosts && echo '$STATIC_IP $HOSTNAME' >> /etc/hosts"

echo "📥 Fetching updated /etc/hosts from head node..."
scp root@$HEAD:/etc/hosts /tmp/hosts.new
cp /tmp/hosts.new /etc/hosts
rm /tmp/hosts.new

# === Install Essential Packages ===
echo "🔧 Installing essential packages..."
apt update
apt install -y openssh-server nfs-common munge slurm-wlm

# === Copy munge key from head node ===
if [[ ! -f $MUNGE_KEY ]]; then
    echo "🔑 Copying munge key from head node..."
    scp root@$HEAD:$MUNGE_KEY $MUNGE_KEY
    chown munge: $MUNGE_KEY
    chmod 400 $MUNGE_KEY
fi

# === Enable and start munge service ===
echo "🛡️ Starting munge service..."
systemctl enable munge
systemctl restart munge

# Verify munge is working
if ! systemctl is-active --quiet munge; then
    echo "❌ Munge service failed to start"
    systemctl status munge
    exit 1
fi

# === Detect and setup Slurm configuration directory ===
echo "🔍 Detecting Slurm configuration directory..."

# Common Slurm config locations
SLURM_CONF_DIRS=(
    "/etc/slurm"
    "/etc/slurm-llnl"
    "/usr/local/etc/slurm"
)

SLURM_CONF=""
SLURM_CONF_DIR=""

# Find existing slurm config directory or create one
for dir in "${SLURM_CONF_DIRS[@]}"; do
    if [[ -d "$dir" ]]; then
        SLURM_CONF_DIR="$dir"
        SLURM_CONF="$dir/slurm.conf"
        echo "✅ Found existing Slurm config directory: $dir"
        break
    fi
done

# If no directory found, create the standard one
if [[ -z "$SLURM_CONF_DIR" ]]; then
    SLURM_CONF_DIR="/etc/slurm"
    SLURM_CONF="$SLURM_CONF_DIR/slurm.conf"
    echo "📁 Creating Slurm config directory: $SLURM_CONF_DIR"
    mkdir -p "$SLURM_CONF_DIR"
fi

# === Copy slurm.conf from head node ===
echo "📋 Copying slurm.conf from head node to $SLURM_CONF..."

# First, try to find slurm.conf on head node
HEAD_SLURM_CONF=""
for dir in "${SLURM_CONF_DIRS[@]}"; do
    if ssh root@$HEAD "test -f $dir/slurm.conf" 2>/dev/null; then
        HEAD_SLURM_CONF="$dir/slurm.conf"
        echo "✅ Found slurm.conf on head node: $HEAD_SLURM_CONF"
        break
    fi
done

if [[ -z "$HEAD_SLURM_CONF" ]]; then
    echo "❌ Could not find slurm.conf on head node. Checked locations:"
    for dir in "${SLURM_CONF_DIRS[@]}"; do
        echo "   - $dir/slurm.conf"
    done
    echo "Please ensure Slurm is properly configured on the head node."
    exit 1
fi

# Copy the configuration file
scp "root@$HEAD:$HEAD_SLURM_CONF" "$SLURM_CONF"

# === Create slurm user and directories if needed ===
echo "👤 Setting up Slurm user and directories..."

if ! id slurm &>/dev/null; then
    echo "Creating slurm user..."
    useradd -r -s /bin/false -d /nonexistent slurm 2>/dev/null || true
fi

# Create necessary slurm directories
SLURM_DIRS=(
    "/var/log/slurm"
    "/var/log/slurm-llnl"
    "/var/spool/slurm"
    "/var/spool/slurm-llnl"
    "/var/run/slurm"
)

for dir in "${SLURM_DIRS[@]}"; do
    if [[ ! -d "$dir" ]]; then
        mkdir -p "$dir"
        chown slurm:slurm "$dir" 2>/dev/null || chown slurm: "$dir"
        echo "Created directory: $dir"
    fi
done

# === Enable and start slurmd service ===
echo "🚀 Starting slurmd service..."

# Try to detect the correct slurmd service name
SLURMD_SERVICE=""
for service in slurmd slurm-wlm slurm-compute; do
    if systemctl list-unit-files | grep -q "$service.service"; then
        SLURMD_SERVICE="$service"
        echo "✅ Found slurmd service: $service"
        break
    fi
done

if [[ -z "$SLURMD_SERVICE" ]]; then
    echo "❌ Could not find slurmd service using detection logic."
    echo "Available Slurm services:"
    systemctl list-unit-files | grep -i slurm
    echo ""
    echo "Trying to use 'slurmd' service directly..."
    SLURMD_SERVICE="slurmd"
fi

systemctl enable "$SLURMD_SERVICE"
systemctl restart "$SLURMD_SERVICE"

# Verify slurmd is working
if ! systemctl is-active --quiet "$SLURMD_SERVICE"; then
    echo "❌ $SLURMD_SERVICE service failed to start"
    echo "Service status:"
    systemctl status "$SLURMD_SERVICE"
    echo "Recent logs:"
    journalctl -u "$SLURMD_SERVICE" -n 20 --no-pager
    exit 1
fi

# === Create and mount shared NFS directory ===
echo "📁 Setting up shared directory $SHARED_DIR..."
mkdir -p "$SHARED_DIR"

# Remove any existing entry for this mount point
sed -i "\|$SHARED_DIR|d" /etc/fstab

# Add NFS mount to fstab
echo "$HEAD:$SHARED_DIR $SHARED_DIR nfs defaults,_netdev 0 0" >> /etc/fstab

# Test NFS mount
echo "🔍 Testing NFS mount..."
if ! mount -t nfs "$HEAD:$SHARED_DIR" "$SHARED_DIR"; then
    echo "❌ Failed to mount NFS share. Please check:"
    echo "   1. NFS server is running on head node"
    echo "   2. $SHARED_DIR is exported on head node"
    echo "   3. This node is allowed to mount the export"
    exit 1
fi

# === Setup Passwordless SSH ===
echo "🔐 Setting up passwordless SSH..."

# Copy SSH public key to head node
ssh-copy-id -i "/root/.ssh/id_rsa.pub" root@$HEAD

# Fetch head node's public key and authorize it locally
ssh root@$HEAD "cat ~/.ssh/id_rsa.pub" >> "/root/.ssh/authorized_keys"

# Remove duplicates and set permissions
sort -u "/root/.ssh/authorized_keys" > "/tmp/auth_keys_tmp"
mv "/tmp/auth_keys_tmp" "/root/.ssh/authorized_keys"
chmod 600 "/root/.ssh/authorized_keys"

# Test passwordless SSH
echo "🔍 Testing passwordless SSH..."
if ssh -o BatchMode=yes root@$HEAD "echo 'Passwordless SSH working ✔'" 2>/dev/null; then
    echo "✅ Passwordless SSH to head node configured successfully"
else
    echo "❌ Passwordless SSH setup failed"
    exit 1
fi

# === Sync /etc/hosts with other nodes (optional) ===
echo "🔄 Syncing /etc/hosts to other cluster nodes..."
grep -E "^$CLUSTER_SUBNET" /etc/hosts | cut -d ' ' -f2 | grep -E "^node[0-9]+" | while read NODE; do
    if [[ "$NODE" != "$HOSTNAME" ]]; then
        echo "→ Attempting to sync with $NODE..."
        if ssh -o BatchMode=yes -o ConnectTimeout=5 "$NODE" "echo 'Connected to $NODE'" &>/dev/null; then
            scp /etc/hosts "$NODE:/tmp/hosts.new"
            ssh "$NODE" "cp /tmp/hosts.new /etc/hosts && rm /tmp/hosts.new"
            echo "  ✅ Synced with $NODE"
        else
            echo "  ⚠️  Could not connect to $NODE (this is normal if node is not set up yet)"
        fi
    fi
done 2>/dev/null || true

# === Final verification ===
echo "🔍 Running final verification..."

# Check services
echo "Service status:"
if systemctl is-active --quiet munge; then
    echo "✅ munge is running"
else
    echo "❌ munge is not running"
fi

if systemctl is-active --quiet "$SLURMD_SERVICE"; then
    echo "✅ $SLURMD_SERVICE is running"
else
    echo "❌ $SLURMD_SERVICE is not running"
fi

# Check NFS mount
if mountpoint -q "$SHARED_DIR"; then
    echo "✅ NFS shared directory is mounted"
else
    echo "❌ NFS shared directory is not mounted"
fi

# Check SSH
if ssh -o BatchMode=yes root@$HEAD "echo 'SSH OK'" &>/dev/null; then
    echo "✅ SSH to head node is working"
else
    echo "❌ SSH to head node failed"
fi

echo ""
echo "🎉 Node $HOSTNAME configured with IP $STATIC_IP!"
echo "📋 Integration status:"
echo "   • Hostname: $HOSTNAME"
echo "   • Static IP: $STATIC_IP"
echo "   • Network interface: $NET_INTERFACE"
echo "   • Munge: $(systemctl is-active munge)"
echo "   • Slurmd: $(systemctl is-active "$SLURMD_SERVICE" 2>/dev/null || echo "NOT FOUND")"
echo "   • NFS mount: $(mountpoint -q "$SHARED_DIR" && echo "OK" || echo "FAILED")"
echo "   • SSH to head: $(ssh -o BatchMode=yes root@$HEAD "echo 'OK'" 2>/dev/null || echo "FAILED")"
echo ""
echo "✅ Setup complete! The node should now be visible in the Slurm cluster."
echo "   Run 'sinfo' on the head node to verify cluster status."s