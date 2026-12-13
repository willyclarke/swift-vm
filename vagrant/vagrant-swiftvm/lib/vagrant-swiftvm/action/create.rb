require "securerandom"

module VagrantPlugins
  module SwiftVM
    module Action
      # Clone the box into the machine's bundle with `swiftvm create`.
      class Create
        def initialize(app, env)
          @app = app
        end

        def call(env)
          machine = env[:machine]
          box_dir = machine.box.directory.to_s
          env[:ui].info(I18n.t("vagrant_swiftvm.creating", box: machine.box.name))
          machine.provider.driver.create(box_dir, machine.provider.bundle_path)
          machine.id = SecureRandom.uuid
          @app.call(env)
        end
      end
    end
  end
end
