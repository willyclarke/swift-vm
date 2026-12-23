module VagrantPlugins
  module SwiftVM
    module Action
      # Turn the Vagrantfile's private networks into the bundle's private network
      # NICs before each boot, so `vagrant reload` picks up changes. The guest side
      # is ConfigureGuestNetworks.
      class PrepareNetworks
        def initialize(app, env)
          @app = app
        end

        def call(env)
          machine = env[:machine]
          Networks.unsupported(machine).each do |type, _|
            env[:ui].warn(I18n.t("vagrant_swiftvm.network_unsupported", type: type))
          end

          attachments = Networks.attachments(machine)
          env[:swiftvm_networks] = attachments

          # Only a machine that has, or had, private networks needs a swiftvm
          # that knows about them.
          marker = machine.data_dir.join("private_networks")
          if attachments.any? || marker.file?
            env[:ui].info(I18n.t("vagrant_swiftvm.preparing_networks")) if attachments.any?
            attachments.each { |attachment| env[:ui].detail(" -- #{attachment}") }
            machine.provider.driver.configure_networks(machine.provider.bundle_path,
                                                       attachments.map(&:cli_spec))
            attachments.any? ? marker.write(attachments.map(&:name).join("\n") + "\n") : marker.delete
          end
          @app.call(env)
        end
      end
    end
  end
end
