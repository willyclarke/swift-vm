module VagrantPlugins
  module SwiftVM
    # config.vm.provider "swiftvm" do |v| ... end
    class Config < Vagrant.plugin("2", :config)
      DISK_SYNC_MODES = %w[automatic fsync none].freeze

      # Number of virtual CPUs. nil keeps the box's Config.json value.
      attr_accessor :cpus
      # Memory in whole GB (SwiftVM's VMConfig.memoryGB is an Int). nil keeps the box's value.
      attr_accessor :memory_gb
      # Disk size in whole GB. The disk only grows: a value below the current size
      # is an error at `vagrant up`. nil keeps the box's size.
      attr_accessor :disk_gb
      # Disk image sync mode: "automatic", "fsync" or "none". nil keeps the box's value.
      attr_accessor :disk_sync
      # The swiftvm CLI: a command name looked up in PATH, or a path.
      attr_accessor :cli
      # Seconds to wait for the guest's DHCP lease after start.
      attr_accessor :ip_timeout

      def initialize
        @cpus       = UNSET_VALUE
        @memory_gb  = UNSET_VALUE
        @disk_gb    = UNSET_VALUE
        @disk_sync  = UNSET_VALUE
        @cli        = UNSET_VALUE
        @ip_timeout = UNSET_VALUE
      end

      def finalize!
        @cpus       = nil if @cpus == UNSET_VALUE
        @memory_gb  = nil if @memory_gb == UNSET_VALUE
        @disk_gb    = nil if @disk_gb == UNSET_VALUE
        @disk_sync  = nil if @disk_sync == UNSET_VALUE
        @disk_sync  = @disk_sync.to_s if @disk_sync
        @cli        = "swiftvm" if @cli == UNSET_VALUE
        @ip_timeout = 120 if @ip_timeout == UNSET_VALUE
      end

      def validate(machine)
        errors = _detected_errors

        errors << "cpus must be a positive whole number" if @cpus && !positive_integer?(@cpus)
        errors << "memory_gb must be a positive whole number of GB" if @memory_gb && !positive_integer?(@memory_gb)
        errors << "disk_gb must be a positive whole number of GB" if @disk_gb && !positive_integer?(@disk_gb)
        if @disk_sync && !DISK_SYNC_MODES.include?(@disk_sync)
          errors << "disk_sync must be one of #{DISK_SYNC_MODES.join(', ')}"
        end
        errors << "ip_timeout must be a positive number of seconds" unless @ip_timeout.is_a?(Numeric) && @ip_timeout > 0
        if Driver.resolve_cli(@cli).nil?
          errors << I18n.t("vagrant_swiftvm.errors.cli_not_found", cli: @cli)
        end

        # Found here, not only when the networks are prepared, so that a mistake
        # stops `vagrant reload` before it halts the machine.
        begin
          Networks.attachments(machine)
        rescue Errors::NetworkConfig => e
          errors << e.extra_data[:message]
        end

        { "SwiftVM Provider" => errors }
      end

      private

      def positive_integer?(value)
        value.is_a?(Integer) && value > 0
      end
    end
  end
end
