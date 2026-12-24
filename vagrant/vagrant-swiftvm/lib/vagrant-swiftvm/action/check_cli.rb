module VagrantPlugins
  module SwiftVM
    module Action
      # Stop before anything is created or changed if the swiftvm CLI is older
      # than this plugin needs.
      class CheckCLI
        def initialize(app, env)
          @app = app
        end

        def call(env)
          env[:machine].provider.driver.check_version!
          @app.call(env)
        end
      end
    end
  end
end
