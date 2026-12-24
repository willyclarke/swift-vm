module VagrantPlugins
  module SwiftVM
    module Cap
      # `grow_root_filesystem` for Linux guests with util-linux: after the disk
      # image has grown, extend the root partition to the end of the disk and
      # the file system with it. Safe to run on every boot: it does nothing
      # when there is no free space behind the partition.
      class GrowRootFilesystem
        SCRIPT = <<~'SH'.freeze
          set -eu
          root=$(findmnt -n -o SOURCE /)
          fstype=$(findmnt -n -o FSTYPE /)
          name=${root#/dev/}
          sys=/sys/class/block/$name
          [ -r "$sys/partition" ] || { echo "the root file system is on $root, which is not a plain partition; grow it by hand" >&2; exit 1; }
          number=$(cat "$sys/partition")
          disk=$(basename "$(dirname "$(readlink -f "$sys")")")
          end=$(( $(cat "$sys/start") + $(cat "$sys/size") ))
          # Only the last partition can grow into the new space.
          for other in /sys/class/block/"$disk"/*/start; do
              if [ "$(cat "$other")" -ge "$end" ]; then
                  echo "$root is not the last partition of /dev/$disk; grow it by hand" >&2
                  exit 1
              fi
          done
          free=$(( $(cat "/sys/class/block/$disk/size") - end ))
          # Sectors of 512 bytes. Less than 2 MiB is alignment and the backup GPT.
          if [ "$free" -gt 4096 ]; then
              echo ", +" | sfdisk -N "$number" --force "/dev/$disk" >/dev/null 2>&1 || true
              partx -u "/dev/$disk"
          fi
          case "$fstype" in
              ext2|ext3|ext4) resize2fs "$root" >/dev/null 2>&1 ;;
              xfs) xfs_growfs / >/dev/null ;;
              btrfs) btrfs filesystem resize max / >/dev/null ;;
              *) echo "cannot grow a $fstype file system; grow it by hand" >&2; exit 1 ;;
          esac
          df -h / | tail -n 1 | awk '{ print $2 }'
        SH

        # Returns the size of the root file system afterwards, as `df -h` prints it.
        def self.grow_root_filesystem(machine)
          size = ""
          machine.communicate.sudo(SCRIPT, shell: "sh") do |type, data|
            size << data if type == :stdout
          end
          size.strip
        end
      end
    end
  end
end
