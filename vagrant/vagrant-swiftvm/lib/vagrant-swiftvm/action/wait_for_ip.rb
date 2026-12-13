require "log4r"

module VagrantPlugins
  module SwiftVM
    module Action
      # Wait for the guest's DHCP lease, so a guest without network fails with a
      # clear message instead of a generic boot timeout.
      class WaitForIP
        def initialize(app, env)
          @app = app
          @logger = Log4r::Logger.new("vagrant::swiftvm::wait_for_ip")
        end

        def call(env)
          machine = env[:machine]
          timeout = machine.provider_config.ip_timeout
          env[:ui].info(I18n.t("vagrant_swiftvm.waiting_for_ip"))

          deadline = Time.now + timeout
          ip = nil
          loop do
            return if env[:interrupted]
            ip = machine.provider.driver.ip(machine.provider.bundle_path)
            break if ip || Time.now >= deadline
            sleep 1
          end
          raise Errors::IPTimeout, timeout: timeout.to_i if ip.nil?

          env[:ui].detail(I18n.t("vagrant_swiftvm.ip_found", ip: ip))
          @app.call(env)
        end
      end
    end
  end
end
