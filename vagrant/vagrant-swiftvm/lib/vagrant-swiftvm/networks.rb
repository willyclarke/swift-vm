require "digest"
require "ipaddr"

module VagrantPlugins
  module SwiftVM
    # Maps `config.vm.network "private_network"` entries to SwiftVM private
    # network attachments (docs/networks-spec.md, section 7).
    module Networks
      # One private network NIC of a machine. `index` counts the machine's
      # private networks from 1, which is also the NIC's position after the
      # NAT NIC: eth1, eth2, ... in a Linux guest.
      Attachment = Struct.new(:index, :name, :mac, :type, :ip, :prefix, :subnet, :auto_config,
                              keyword_init: true) do
        # The value of `swiftvm configure --network`.
        def cli_spec
          spec = "#{name},mac=#{mac}"
          spec += ",subnet=#{subnet}" if subnet
          spec += ",dhcp" if type == :dhcp
          spec
        end

        def netmask
          IPAddr.new("255.255.255.255").mask(prefix).to_s
        end

        # What Vagrant's `configure_networks` guest capability expects, plus the
        # MAC so a guest can find the NIC without relying on interface order.
        def guest_network
          { type: type, interface: index, mac_address: mac, ip: ip, netmask: (netmask if ip),
            auto_config: auto_config }.compact
        end

        def to_s
          type == :dhcp ? "#{name}: DHCP (#{mac})" : "#{name}: #{ip}/#{prefix} (#{mac})"
        end
      end

      module_function

      # The attachments of `machine`, in Vagrantfile order.
      # Raises Errors::NetworkConfig for a private network that cannot work.
      def attachments(machine)
        private_networks = machine.config.vm.networks.select { |type, _| type == :private_network }
        private_networks.each_with_index.map do |(_, options), i|
          attachment(machine, options, i + 1)
        end
      end

      # Networks of other kinds that the Vagrantfile asks for and the provider
      # cannot give, as [type, options] pairs. Vagrant's own SSH port forward
      # is not one of them.
      def unsupported(machine)
        machine.config.vm.networks.select do |type, options|
          type == :public_network || (type == :forwarded_port && options[:id] != "ssh")
        end
      end

      def attachment(machine, options, index)
        dhcp = options[:type].to_s == "dhcp"
        if !dhcp && options[:ip].to_s.empty?
          raise Errors::NetworkConfig, message: "private network #{index} needs an `ip`, or `type: \"dhcp\"`"
        end

        ip = prefix = subnet = nil
        unless dhcp
          ip, prefix, subnet = static_address(options, index)
        end
        name = (options[:swiftvm__network] || default_name(machine, subnet)).to_s
        unless name.match?(/\A[a-z0-9-]{1,40}\z/)
          raise Errors::NetworkConfig,
            message: "swiftvm__network \"#{name}\" is not a valid network name: use lowercase letters, " \
                     "digits and \"-\", at most 40 characters"
        end

        Attachment.new(index: index, name: name, mac: mac_address(machine, name, index),
                       type: dhcp ? :dhcp : :static, ip: ip, prefix: prefix, subnet: subnet,
                       auto_config: options.fetch(:auto_config, true))
      end

      # [ip, prefix length, subnet in CIDR notation] of a static private network.
      def static_address(options, index)
        ip = options[:ip].to_s
        netmask = (options[:netmask] || 24).to_s
        begin
          address = IPAddr.new(ip)
          raise IPAddr::InvalidAddressError, "not IPv4" unless address.ipv4?
          network = IPAddr.new("#{ip}/#{netmask}")
        rescue IPAddr::Error
          raise Errors::NetworkConfig,
            message: "private network #{index}: \"#{ip}\" with netmask \"#{netmask}\" is not an IPv4 address"
        end
        prefix = network.prefix
        unless (8..29).cover?(prefix)
          raise Errors::NetworkConfig,
            message: "private network #{index}: netmask #{netmask} is not supported (use /8 to /29)"
        end

        range = network.to_range
        host = IPAddr.new(range.last.to_i - 1, Socket::AF_INET)
        reserved = { range.first => "the network address", range.last => "the broadcast address",
                     host => "the Mac's address on this network (the last usable one)" }
        if (reason = reserved[address])
          raise Errors::NetworkConfig,
            message: "private network #{index}: #{ip} is #{reason} in #{network}/#{prefix}; choose another"
        end
        [ip, prefix, "#{network}/#{prefix}"]
      end

      # Machines of one Vagrantfile on the same subnet share a network; other
      # projects and other subnets get their own.
      def default_name(machine, subnet)
        digest = Digest::SHA256.hexdigest("#{machine.env.root_path}|#{subnet || 'dhcp'}")
        "vagrant-#{digest[0, 8]}"
      end

      # A locally administered unicast MAC that stays the same for the life of
      # the machine, so `vagrant reload` keeps it and guests can pin to it.
      def mac_address(machine, name, index)
        digest = Digest::SHA256.digest("#{machine.id}|#{name}|#{index}")
        (["02"] + digest.bytes.first(5).map { |byte| format("%02x", byte) }).join(":")
      end
    end
  end
end
