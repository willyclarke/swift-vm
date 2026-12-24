module VagrantPlugins
  module SwiftVM
    module Action
      # Apply cpus / memory_gb / disk_gb / disk_sync from the Vagrantfile before each boot,
      # so `vagrant reload` picks up changes. Unset values keep the box's.
      class Configure
        def initialize(app, env)
          @app = app
        end

        def call(env)
          machine = env[:machine]
          config = machine.provider_config
          settings = { cpus: config.cpus, memory_gb: config.memory_gb, disk_gb: config.disk_gb,
                       disk_sync: config.disk_sync }.compact
          unless settings.empty?
            env[:ui].info(I18n.t("vagrant_swiftvm.configuring"))
            settings.each { |key, value| env[:ui].detail(" -- #{key}: #{value}") }
            machine.provider.driver.configure(machine.provider.bundle_path, **settings)
          end
          @app.call(env)
        end
      end
    end
  end
end
