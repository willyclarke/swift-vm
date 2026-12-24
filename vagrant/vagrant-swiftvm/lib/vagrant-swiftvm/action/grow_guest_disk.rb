module VagrantPlugins
  module SwiftVM
    module Action
      # With `disk_gb` set, let the guest use the whole disk: the provider only
      # grows the disk image, and the partition and file system are the guest's.
      # A guest that cannot do it gets a warning, not an error: it still works.
      class GrowGuestDisk
        def initialize(app, env)
          @app = app
        end

        def call(env)
          machine = env[:machine]
          if machine.provider_config.disk_gb
            if machine.guest.capability?(:grow_root_filesystem)
              begin
                size = machine.guest.capability(:grow_root_filesystem)
                env[:ui].info(I18n.t("vagrant_swiftvm.root_filesystem", size: size))
              rescue Vagrant::Errors::VagrantError => e
                env[:ui].warn(I18n.t("vagrant_swiftvm.grow_failed", message: e.message.strip))
              end
            else
              env[:ui].warn(I18n.t("vagrant_swiftvm.grow_unsupported", guest: machine.guest.name))
            end
          end
          @app.call(env)
        end
      end
    end
  end
end
