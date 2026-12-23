require "shellwords"

module VagrantPlugins
  module SwiftVM
    module Cap
      # `configure_networks` for Void Linux, whose network is managed by dhcpcd:
      # each NIC gets a block in /etc/dhcpcd.conf, which dhcpcd then applies.
      class ConfigureNetworks
        CONF = "/etc/dhcpcd.conf".freeze
        BEGIN_MARK = "# VAGRANT-BEGIN".freeze
        END_MARK = "# VAGRANT-END".freeze

        def self.configure_networks(machine, networks)
          machine.communicate.sudo(script(networks), shell: "sh")
        end

        # One POSIX shell script for all NICs, so it either all applies or fails.
        def self.script(networks)
          lines = ["set -e", "conf=#{CONF}", "block=$(mktemp)", "ifaces="]
          networks.each do |network|
            mac = Shellwords.escape(network[:mac_address].to_s.downcase)
            fallback = "eth#{network[:interface]}"
            # Find the NIC by its MAC; the name is only a fallback.
            lines << "iface=$(grep -ilx #{mac} /sys/class/net/*/address 2>/dev/null | head -n 1 | cut -d/ -f5)"
            lines << "[ -n \"$iface\" ] || iface=#{fallback}"
            lines << "[ -d \"/sys/class/net/$iface\" ] || { echo \"no network interface with MAC #{mac} or named #{fallback}\" >&2; exit 1; }"
            lines << "echo \"interface $iface\" >> \"$block\""
            if network[:type].to_s == "dhcp"
              # An address by DHCP, but the default route stays on the NAT NIC.
              lines << "echo nogateway >> \"$block\""
            else
              prefix = IPAddr.new(network[:netmask]).to_i.to_s(2).count("1")
              address = Shellwords.escape("#{network[:ip]}/#{prefix}")
              lines << "echo static ip_address=#{address} >> \"$block\""
              lines << "echo nogateway >> \"$block\""
              lines << "want_#{network[:interface]}=#{address}"
              lines << "iface_#{network[:interface]}=$iface"
            end
            lines << "ifaces=\"$ifaces $iface\""
          end

          # Replace this plugin's block in dhcpcd.conf, keeping everything else.
          lines << "touch \"$conf\""
          lines << "sed -i '/^#{BEGIN_MARK}$/,/^#{END_MARK}$/d' \"$conf\""
          lines << "{ echo '#{BEGIN_MARK}'; cat \"$block\"; echo '#{END_MARK}'; } >> \"$conf\""
          lines << "rm -f \"$block\""
          # Have a running dhcpcd apply it now; without one, the static part below does.
          lines << "for iface in $ifaces; do ip link set \"$iface\" up; " \
                   "if pgrep -x dhcpcd >/dev/null 2>&1; then dhcpcd -n \"$iface\" >/dev/null 2>&1 || true; fi; done"

          networks.reject { |network| network[:type].to_s == "dhcp" }.each do |network|
            n = network[:interface]
            # Make sure the NIC ends up with exactly the wanted IPv4 address: wait for
            # dhcpcd, set it by hand if that did not happen, and drop any other one
            # (a link-local address, or the address from before a `vagrant reload`).
            lines << "i=0; while [ $i -lt 20 ] && ! ip -4 -o addr show dev \"$iface_#{n}\" | grep -qF \" $want_#{n} \"; do sleep 0.5; i=$((i + 1)); done"
            lines << "ip -4 -o addr show dev \"$iface_#{n}\" | grep -qF \" $want_#{n} \" || ip addr add \"$want_#{n}\" dev \"$iface_#{n}\""
            lines << "for other in $(ip -4 -o addr show dev \"$iface_#{n}\" | awk '{ print $4 }'); do " \
                     "[ \"$other\" = \"$want_#{n}\" ] || ip addr del \"$other\" dev \"$iface_#{n}\"; done"
          end
          lines.join("\n") + "\n"
        end
      end
    end
  end
end
