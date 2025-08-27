#!/bin/bash

# Proxmox to KubeVirt VM Migration Script
# This script migrates a Proxmox VM to KubeVirt

set -e

# Color codes for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Configuration
PROXMOX_HOST=""
PROXMOX_USER="root"
PROXMOX_STORAGE="local-lvm"
VM_ID=""
VM_NAME=""
NAMESPACE="default"
OUTPUT_DIR="./migration-output"
STORAGE_CLASS="local-path"
ACCESS_MODE="ReadWriteOnce"

# Function to print colored output
print_info() {
    echo -e "${GREEN}[INFO]${NC} $1"
}

print_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

print_warning() {
    echo -e "${YELLOW}[WARNING]${NC} $1"
}

# Function to display usage
usage() {
    cat << EOF
Usage: $0 [OPTIONS]

Options:
    -h, --host          Proxmox host/IP address (required)
    -u, --user          Proxmox user (default: root)
    -i, --vmid          VM ID in Proxmox (required)
    -n, --name          Name for the KubeVirt VM (required)
    -s, --storage       Proxmox storage name (default: local-lvm)
    -k, --namespace     Kubernetes namespace (default: default)
    -o, --output        Output directory (default: ./migration-output)
    -c, --storage-class Storage class for PVC (default: local-path)
    --help              Display this help message

Example:
    $0 -h 192.168.1.100 -i 100 -n my-migrated-vm
EOF
    exit 1
}

# Parse command line arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        -h|--host)
            PROXMOX_HOST="$2"
            shift 2
            ;;
        -u|--user)
            PROXMOX_USER="$2"
            shift 2
            ;;
        -i|--vmid)
            VM_ID="$2"
            shift 2
            ;;
        -n|--name)
            VM_NAME="$2"
            shift 2
            ;;
        -s|--storage)
            PROXMOX_STORAGE="$2"
            shift 2
            ;;
        -k|--namespace)
            NAMESPACE="$2"
            shift 2
            ;;
        -o|--output)
            OUTPUT_DIR="$2"
            shift 2
            ;;
        -c|--storage-class)
            STORAGE_CLASS="$2"
            shift 2
            ;;
        --help)
            usage
            ;;
        *)
            print_error "Unknown option: $1"
            usage
            ;;
    esac
done

# Validate required arguments
if [[ -z "$PROXMOX_HOST" ]] || [[ -z "$VM_ID" ]] || [[ -z "$VM_NAME" ]]; then
    print_error "Missing required arguments"
    usage
fi

# Create output directory
mkdir -p "$OUTPUT_DIR"

# Function to get VM configuration from Proxmox
get_vm_config() {
    print_info "Fetching VM configuration from Proxmox..."
    
    ssh "${PROXMOX_USER}@${PROXMOX_HOST}" "qm config $VM_ID" > "$OUTPUT_DIR/vm-config.txt"
    
    # Parse configuration
    VM_MEMORY=$(grep "^memory:" "$OUTPUT_DIR/vm-config.txt" | awk '{print $2}')
    VM_CORES=$(grep "^cores:" "$OUTPUT_DIR/vm-config.txt" | awk '{print $2}')
    VM_SOCKETS=$(grep "^sockets:" "$OUTPUT_DIR/vm-config.txt" | awk '{print $2}')
    
    # Default values if not found
    VM_MEMORY=${VM_MEMORY:-2048}
    VM_CORES=${VM_CORES:-2}
    VM_SOCKETS=${VM_SOCKETS:-1}
    
    VM_CPUS=$((VM_CORES * VM_SOCKETS))
    
    print_info "VM Configuration:"
    print_info "  Memory: ${VM_MEMORY}Mi"
    print_info "  CPUs: ${VM_CPUS}"
}

# Function to export VM disk from Proxmox
export_vm_disk() {
    print_info "Exporting VM disk from Proxmox..."
    
    # Get disk information
    DISK_INFO=$(ssh "${PROXMOX_USER}@${PROXMOX_HOST}" "qm config $VM_ID | grep -E '^(scsi|virtio|ide|sata)[0-9]:' | head -1")
    
    if [[ -z "$DISK_INFO" ]]; then
        print_error "No disk found for VM $VM_ID"
        exit 1
    fi
    
    # Parse disk path
    DISK_PATH=$(echo "$DISK_INFO" | sed -n 's/.*\(\/dev\/[^,]*\).*/\1/p')
    if [[ -z "$DISK_PATH" ]]; then
        # Try LVM path format
        DISK_PATH=$(echo "$DISK_INFO" | sed -n 's/.*\([^:]*:vm-[^,]*\).*/\1/p')
    fi
    
    print_info "Found disk: $DISK_PATH"
    
    # Export disk to qcow2 format
    EXPORT_FILE="$OUTPUT_DIR/${VM_NAME}-disk.qcow2"
    print_info "Exporting disk to $EXPORT_FILE..."
    
    ssh "${PROXMOX_USER}@${PROXMOX_HOST}" \
        "qemu-img convert -O qcow2 '$DISK_PATH' -" > "$EXPORT_FILE"
    
    # Get disk size
    DISK_SIZE=$(qemu-img info "$EXPORT_FILE" | grep "virtual size" | awk '{print $3}' | sed 's/G/Gi/')
    
    print_info "Disk exported successfully. Size: $DISK_SIZE"
}

# Function to create KubeVirt DataVolume manifest
create_datavolume_manifest() {
    print_info "Creating DataVolume manifest..."
    
    cat > "$OUTPUT_DIR/${VM_NAME}-datavolume.yaml" << EOF
apiVersion: cdi.kubevirt.io/v1beta1
kind: DataVolume
metadata:
  name: ${VM_NAME}-disk
  namespace: ${NAMESPACE}
spec:
  source:
    upload: {}
  pvc:
    accessModes:
      - ${ACCESS_MODE}
    resources:
      requests:
        storage: ${DISK_SIZE}
    storageClassName: ${STORAGE_CLASS}
EOF
    
    print_info "DataVolume manifest created: ${VM_NAME}-datavolume.yaml"
}

# Function to create KubeVirt VM manifest
create_vm_manifest() {
    print_info "Creating KubeVirt VM manifest..."
    
    cat > "$OUTPUT_DIR/${VM_NAME}-vm.yaml" << EOF
apiVersion: kubevirt.io/v1
kind: VirtualMachine
metadata:
  name: ${VM_NAME}
  namespace: ${NAMESPACE}
  labels:
    app: ${VM_NAME}
    migrated-from: proxmox
    original-vmid: "${VM_ID}"
spec:
  running: false
  template:
    metadata:
      labels:
        kubevirt.io/vm: ${VM_NAME}
    spec:
      domain:
        cpu:
          cores: ${VM_CPUS}
        memory:
          guest: ${VM_MEMORY}Mi
        devices:
          disks:
          - name: rootdisk
            disk:
              bus: virtio
          - name: cloudinit
            disk:
              bus: virtio
          interfaces:
          - name: default
            masquerade: {}
        machine:
          type: q35
      networks:
      - name: default
        pod: {}
      volumes:
      - name: rootdisk
        dataVolume:
          name: ${VM_NAME}-disk
      - name: cloudinit
        cloudInitNoCloud:
          userData: |
            #cloud-config
            hostname: ${VM_NAME}
            ssh_pwauth: true
            disable_root: false
            ssh_authorized_keys: []
EOF
    
    print_info "VM manifest created: ${VM_NAME}-vm.yaml"
}

# Function to create migration script
create_migration_script() {
    print_info "Creating migration script..."
    
    cat > "$OUTPUT_DIR/apply-migration.sh" << 'EOF_SCRIPT'
#!/bin/bash

# KubeVirt Migration Apply Script

set -e

VM_NAME="__VM_NAME__"
NAMESPACE="__NAMESPACE__"
DISK_FILE="__DISK_FILE__"

echo "Starting KubeVirt migration for VM: $VM_NAME"

# Check if kubectl is available
if ! command -v kubectl &> /dev/null; then
    echo "Error: kubectl is not installed"
    exit 1
fi

# Check if virtctl is available
if ! command -v virtctl &> /dev/null; then
    echo "Warning: virtctl is not installed. Some operations will be skipped."
    echo "Install virtctl from: https://github.com/kubevirt/kubevirt/releases"
fi

# Apply DataVolume
echo "Creating DataVolume..."
kubectl apply -f ${VM_NAME}-datavolume.yaml

# Wait for DataVolume to be ready
echo "Waiting for DataVolume to be ready for upload..."
kubectl wait --for=condition=Ready datavolume/${VM_NAME}-disk -n ${NAMESPACE} --timeout=60s || true

# Upload disk image if virtctl is available
if command -v virtctl &> /dev/null; then
    echo "Uploading disk image..."
    virtctl image-upload dv ${VM_NAME}-disk \
        --namespace=${NAMESPACE} \
        --image-path=${DISK_FILE} \
        --insecure \
        --wait-secs=300
else
    echo "Skipping disk upload (virtctl not available)"
    echo "You can upload the disk manually using:"
    echo "  virtctl image-upload dv ${VM_NAME}-disk --namespace=${NAMESPACE} --image-path=${DISK_FILE}"
fi

# Apply VM manifest
echo "Creating VirtualMachine..."
kubectl apply -f ${VM_NAME}-vm.yaml

echo "Migration completed!"
echo ""
echo "To start the VM, run:"
echo "  kubectl patch virtualmachine ${VM_NAME} -n ${NAMESPACE} --type merge -p '{\"spec\":{\"running\":true}}'"
echo "Or using virtctl:"
echo "  virtctl start ${VM_NAME} -n ${NAMESPACE}"
EOF_SCRIPT

    # Replace placeholders
    sed -i "s/__VM_NAME__/${VM_NAME}/g" "$OUTPUT_DIR/apply-migration.sh"
    sed -i "s/__NAMESPACE__/${NAMESPACE}/g" "$OUTPUT_DIR/apply-migration.sh"
    sed -i "s/__DISK_FILE__/${VM_NAME}-disk.qcow2/g" "$OUTPUT_DIR/apply-migration.sh"
    
    chmod +x "$OUTPUT_DIR/apply-migration.sh"
    
    print_info "Migration script created: apply-migration.sh"
}

# Main execution
main() {
    print_info "Starting Proxmox to KubeVirt migration"
    print_info "Source: Proxmox VM ID $VM_ID on $PROXMOX_HOST"
    print_info "Target: KubeVirt VM '$VM_NAME' in namespace '$NAMESPACE'"
    
    # Get VM configuration
    get_vm_config
    
    # Export VM disk
    export_vm_disk
    
    # Create Kubernetes manifests
    create_datavolume_manifest
    create_vm_manifest
    
    # Create migration apply script
    create_migration_script
    
    print_info "Migration preparation completed!"
    print_info "Output files in: $OUTPUT_DIR"
    print_info ""
    print_info "Next steps:"
    print_info "1. Copy the $OUTPUT_DIR directory to your Kubernetes cluster"
    print_info "2. Ensure KubeVirt and CDI are installed on your cluster"
    print_info "3. Run: cd $OUTPUT_DIR && ./apply-migration.sh"
    print_info ""
    print_warning "Note: The original VM in Proxmox will remain unchanged"
}

# Run main function
main
