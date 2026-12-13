module VagrantPlugins
  module SwiftVM
    module Action
      # `swiftvm stop`: ACPI shutdown with power-off after the timeout, or an
      # immediate power-off when forced (`vagrant halt -f`, destroy).
      class Stop
        def initialize(app, env, force: false)
          @app = app
          @force = force
        end

        def call(env)
          machine = env[:machine]
          force = @force || env[:force_halt]
          if machine.state.id == :running
            env[:ui].info(I18n.t(force ? "vagrant_swiftvm.powering_off" : "vagrant_swiftvm.stopping"))
            machine.provider.driver.stop(machine.provider.bundle_path, force: !!force)
          end
          @app.call(env)
        end
      end
    end
  end
end
