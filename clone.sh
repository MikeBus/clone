#!/bin/bash

SOURCE="/dev/mmcblk0"
DESTINATION="/dev/sda"

show_help() {
    echo "Usage: $0 [OPTIONS]"
    echo
    echo "Clone partition structure from one disk to another and replicate file systems."
    echo
    echo "Options:"
    echo "  -s, --source      Source disk (default: /dev/mmcblk0)"
    echo "  -d, --destination Destination disk (default: /dev/sda)"
    echo "  -h, --help        Show this help message and exit"
    echo
    exit 0
}

while [[ "$#" -gt 0 ]]; do
    case "$1" in
        -s|--source)
            SOURCE="${2%/}"
            shift 2
            ;;
        -d|--destination)
            DESTINATION="${2%/}"
            shift 2
            ;;
        -h|--help)
            show_help
            ;;
        *)
            echo "Unknown option: $1"
            show_help
            ;;
    esac
done

# Build a partition device path for a given disk and partition number.
# eMMC, NVMe and loop devices need a "p" separator; SATA/virtio disks do not.
part_name() {
    local disk="$1"
    local num="$2"
    local base
    base="$(basename "$disk")"
    case "$base" in
        mmcblk*|nvme*|loop*)
            printf '%sp%s' "$disk" "$num"
            ;;
        *)
            printf '%s%s' "$disk" "$num"
            ;;
    esac
}

# List partition numbers belonging to a given disk.
list_part_nums() {
    local disk="$1"
    local disk_base
    disk_base="$(basename "$disk")"
    lsblk -nr -o NAME,TYPE "$disk" \
        | awk -v parent="$disk_base" '$2=="part" && $1!=parent {print $1}' \
        | grep -oE '[0-9]+$' \
        | sort -n
}

if [[ ! -b "$SOURCE" ]]; then
    echo "Source $SOURCE is not a block device." >&2
    exit 1
fi
if [[ ! -b "$DESTINATION" ]]; then
    echo "Destination $DESTINATION is not a block device." >&2
    exit 1
fi
if [[ "$SOURCE" == "$DESTINATION" ]]; then
    echo "Source and destination cannot be the same device." >&2
    exit 1
fi

echo "Source disk:      $SOURCE"
echo "Destination disk: $DESTINATION"
read -p "Are you sure you want to clone the partition structure and file systems? This will overwrite $DESTINATION. (y/N): " CONFIRM
if [[ "$CONFIRM" != "y" && "$CONFIRM" != "Y" ]]; then
    echo "Operation cancelled."
    exit 1
fi

echo "Clearing all partition and filesystem metadata from $DESTINATION..."
sgdisk --zap-all "$DESTINATION" || { echo "Failed to zap $DESTINATION."; exit 1; }

echo "Backing up partition table from $SOURCE..."
sgdisk --backup=table.bak "$SOURCE" || { echo "Failed to backup partition table from $SOURCE."; exit 1; }

echo "Restoring partition table to $DESTINATION..."
sgdisk --load-backup=table.bak "$DESTINATION" || { echo "Failed to restore partition table to $DESTINATION."; exit 1; }

echo "Randomizing GUIDs for $DESTINATION..."
sgdisk --randomize-guids "$DESTINATION" || { echo "Failed to randomize GUIDs on $DESTINATION."; exit 1; }

echo "Flushing disk writes..."
sync

echo "Reloading partition table on $DESTINATION..."
partprobe "$DESTINATION" || {
    echo "partprobe failed, forcing partition table reread..."
    blockdev --rereadpt "$DESTINATION" || { echo "Failed to reread partition table."; exit 1; }
}

udevadm settle

echo "Replicating file systems..."
for PART_NUM in $(list_part_nums "$DESTINATION"); do
    DEST_PART="$(part_name "$DESTINATION" "$PART_NUM")"
    SOURCE_PART="$(part_name "$SOURCE" "$PART_NUM")"

    echo "Processing destination partition: $DEST_PART"
    echo "Corresponding source partition:   $SOURCE_PART"

    SRC_FSTYPE=$(blkid -o value -s TYPE "$SOURCE_PART")
    echo "Source partition: $SOURCE_PART, Detected filesystem: ${SRC_FSTYPE:-None}"

    if [[ -n "$SRC_FSTYPE" ]]; then
        case "$SRC_FSTYPE" in
            ext[234])
                echo "Creating ext4 filesystem on $DEST_PART..."
                mkfs.ext4 -F "$DEST_PART" && echo "ext4 filesystem created successfully on $DEST_PART."
                ;;
            vfat|fat32)
                echo "Creating FAT32 filesystem on $DEST_PART..."
                mkfs.vfat -F 32 "$DEST_PART" && echo "FAT32 filesystem created successfully on $DEST_PART."
                ;;
            swap)
                echo "Creating swap on $DEST_PART..."
                mkswap "$DEST_PART" && echo "Swap filesystem created successfully on $DEST_PART."
                ;;
            *)
                echo "Unsupported filesystem $SRC_FSTYPE on $SOURCE_PART. Skipping $DEST_PART..."
                ;;
        esac
    else
        echo "Source partition $SOURCE_PART has no filesystem. Leaving $DEST_PART empty."
    fi
done

echo "Flushing all writes before UUID adjustments..."
sync

echo "Adjusting filesystem UUIDs..."
for PART_NUM in $(list_part_nums "$DESTINATION"); do
    DEST_PART="$(part_name "$DESTINATION" "$PART_NUM")"
    SOURCE_PART="$(part_name "$SOURCE" "$PART_NUM")"
    FSTYPE=$(blkid -o value -s TYPE "$DEST_PART")

    echo "Processing destination partition: $DEST_PART (type: ${FSTYPE:-none})"
    echo "Corresponding source partition:   $SOURCE_PART"

    if [[ -n "$FSTYPE" ]]; then
        case "$FSTYPE" in
            ext[234])
                echo "Checking filesystem on $DEST_PART..."
                e2fsck -f "$DEST_PART" && tune2fs -U random "$DEST_PART" && echo "Updated UUID for $DEST_PART."
                sync
                ;;
            swap)
                mkswap -U "$(uuidgen)" "$DEST_PART" && echo "Updated UUID for $DEST_PART."
                sync
                ;;
            vfat|fat32)
                SRC_LABEL=$(blkid -o value -s LABEL "$SOURCE_PART")
                echo "Source FAT32 label for $SOURCE_PART: ${SRC_LABEL:-<none>}"

                if [[ -n "$SRC_LABEL" ]]; then
                    echo "Setting FAT32 label: $SRC_LABEL on $DEST_PART..."
                    if ! fatlabel "$DEST_PART" "$SRC_LABEL"; then
                        echo "Error: FAT32 label '$SRC_LABEL' failed to set on $DEST_PART."
                    else
                        echo "Updated label and UUID for $DEST_PART with label: $SRC_LABEL."
                    fi
                else
                    echo "Source FAT32 partition $SOURCE_PART has no label. Skipping label assignment."
                fi

                SRC_PARTLABEL=$(blkid -o value -s PARTLABEL "$SOURCE_PART")
                echo "Source PARTLABEL for $SOURCE_PART: ${SRC_PARTLABEL:-<none>}"

                if [[ -n "$SRC_PARTLABEL" ]]; then
                    echo "Setting PARTLABEL: $SRC_PARTLABEL on $DEST_PART..."
                    sgdisk --change-name="${PART_NUM}:${SRC_PARTLABEL}" "$DESTINATION" && echo "Updated PARTLABEL for $DEST_PART to $SRC_PARTLABEL."
                else
                    echo "Source partition $SOURCE_PART has no PARTLABEL. Skipping PARTLABEL update."
                fi

                sync
                partprobe "$DESTINATION"
                udevadm settle
                ;;
            *)
                echo "Filesystem type $FSTYPE on $DEST_PART not supported for UUID adjustment."
                ;;
        esac
    else
        echo "Skipping $DEST_PART: No filesystem detected."
    fi
done

echo "Forcing partition table reread after UUID updates..."
blockdev --rereadpt "$DESTINATION" || echo "Warning: Could not reread partition table."
udevadm settle
sync

rm -f table.bak

echo "Partition cloning, file system replication, and UUID adjustment complete."
