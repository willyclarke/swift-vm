require "log4r"
require "vagrant/util/platform"

module VagrantPlugins
  module SwiftVM
    class Provider < Vagrant.plugin("2", :provider)
      def self.usable?(raise_error = false)
        return true if Vagrant::Util::Platform.darwin?
        raise Errors::MacOSRequired if raise_error
        false
      end

      def initialize(machine)
        @machine = machine
        @logger = Log4r::Logger.new("vagrant::swiftvm::provider")
      end

      def action(name)
        action_method = "action_#{name}"
        return Action.send(action_method) if Action.respond_to?(action_method)
        nil
      end

      def driver
        @driver ||= Driver.new(@machine.provider_config.cli)
      end

      # The machine's bundle. Derived from the data dir, never stored, so the
      # project directory can be moved.
      def bundle_path
        @machine.data_dir.join("vm.bundle").to_s
      end

      def state
        state_id =
          if @machine.id.nil?
            :not_created
          else
            status = driver.status(bundle_path)
            if status == :not_created
              # The bundle is gone (deleted by hand?): forget the machine.
              @logger.info("Bundle missing at #{bundle_path}; clearing machine id")
              @machine.id = nil
            end
            status
          end

        short = I18n.t("vagrant_swiftvm.states.short_#{state_id}")
        long  = I18n.t("vagrant_swiftvm.states.long_#{state_id}")
        state_id = Vagrant::MachineState::NOT_CREATED_ID if state_id == :not_created
        Vagrant::MachineState.new(state_id, short, long)
      end

      # nil until the guest is running and has an address, which makes Vagrant keep waiting.
      def ssh_info
        return nil if state.id != :running
        host = driver.ip(bundle_path)
        return nil if host.nil?
        { host: host, port: 22 }
      end

      def to_s
        "SwiftVM (#{@machine.id || 'new'})"
      end
    end
  end
end
