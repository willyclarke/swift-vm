module VagrantPlugins
  module SwiftVM
    module Action
      # Give the private network NICs their addresses inside the guest, through
      # the guest's `configure_networks` capability. This plugin brings one for
      # Void Linux; Vagrant has them for most other distributions.
      class ConfigureGuestNetworks
        def initialize(app, env)
          @app = app
        end

        def call(env)
          machine = env[:machine]
          networks = (env[:swiftvm_networks] || []).select(&:auto_config).map(&:guest_network)
          unless networks.empty?
            unless machine.guest.capability?(:configure_networks)
              raise Errors::GuestNetworksUnsupported, guest: machine.guest.name
            end
            env[:ui].info(I18n.t("vagrant_swiftvm.configuring_guest_networks"))
            machine.guest.capability(:configure_networks, networks)
          end
          @app.call(env)
        end
      end
    end
  end
end
