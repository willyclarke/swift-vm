module VagrantPlugins
  module SwiftVM
    module Action
      class Start
        def initialize(app, env)
          @app = app
        end

        def call(env)
          machine = env[:machine]
          env[:ui].info(I18n.t("vagrant_swiftvm.starting"))
          machine.provider.driver.start(machine.provider.bundle_path)
          @app.call(env)
        end
      end
    end
  end
end
