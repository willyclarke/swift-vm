module VagrantPlugins
  module SwiftVM
    module Action
      class Destroy
        def initialize(app, env)
          @app = app
        end

        def call(env)
          machine = env[:machine]
          env[:ui].info(I18n.t("vagrant_swiftvm.destroying"))
          machine.provider.driver.destroy(machine.provider.bundle_path)
          machine.id = nil
          @app.call(env)
        end
      end
    end
  end
end
