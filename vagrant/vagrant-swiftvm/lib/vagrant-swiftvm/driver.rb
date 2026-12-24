require "log4r"
require "vagrant/util/subprocess"
require "vagrant/util/which"

module VagrantPlugins
  module SwiftVM
    # The only place that runs the swiftvm CLI. Each method maps to one subcommand;
    # see docs/vagrant-provider-spec.md, section 3, for their contract.
    class Driver
      EXIT_SUCCESS     = 0
      EXIT_NOT_READY   = 3
      EXIT_WRONG_STATE = 4

      # The executable for a configured `cli` value, or nil if it cannot be found.
      def self.resolve_cli(cli)
        return nil if cli.nil? || cli.to_s.empty?
        if cli.to_s.include?("/")
          path = File.expand_path(cli.to_s)
          File.file?(path) && File.executable?(path) ? path : nil
        else
          Vagrant::Util::Which.which(cli.to_s)
        end
      end

      def initialize(cli)
        @cli = self.class.resolve_cli(cli)
        raise Errors::CLINotFound, cli: cli if @cli.nil?
        @logger = Log4r::Logger.new("vagrant::swiftvm::driver")
      end

      # The oldest swiftvm this plugin works with: the release that has every
      # option the plugin passes (`configure --disk-gb` came last).
      MIN_CLI_VERSION = "0.3.0"

      # The CLI's version string, e.g. "0.3.0 (6a94a6d)".
      def version
        @version ||= execute("version").stdout.strip
      end

      # Raise unless the CLI is new enough, so an old one is reported as such
      # and not through a usage error of whichever option it lacks.
      def check_version!
        number = version[/\A\d+(\.\d+)*/]
        return if number && Gem::Version.new(number) >= Gem::Version.new(MIN_CLI_VERSION)
        raise Errors::CLITooOld, cli: @cli, version: version, required: MIN_CLI_VERSION
      end

      # Clone a box directory into a new bundle with a fresh machine identity.
      def create(source_dir, bundle)
        execute("create", source_dir, bundle)
      end

      # Change CPU, memory, disk size and disk sync; nil values keep what the
      # bundle has. The disk only grows; swiftvm refuses to shrink it.
      def configure(bundle, cpus: nil, memory_gb: nil, disk_gb: nil, disk_sync: nil)
        args = []
        args += ["--cpus", cpus] if cpus
        args += ["--memory-gb", memory_gb] if memory_gb
        args += ["--disk-gb", disk_gb] if disk_gb
        args += ["--disk-sync", disk_sync] if disk_sync
        return if args.empty?
        execute("configure", bundle, *args)
      end

      # Replace the bundle's private network NICs with the given
      # `--network` values (NAME,mac=MAC[,subnet=CIDR][,dhcp]); none removes them all.
      def configure_networks(bundle, specs)
        execute("configure", bundle, "--no-networks", *specs.flat_map { |spec| ["--network", spec] })
      end

      # Start the VM in the background; returns once it is running.
      # Already running is not an error.
      def start(bundle, timeout: 30)
        execute("start", bundle, "--timeout", timeout, allowed: [EXIT_SUCCESS, EXIT_WRONG_STATE])
      end

      # Graceful stop, then power-off after the timeout. Stopped already is fine.
      def stop(bundle, force: false, timeout: 60)
        args = ["stop", bundle, "--timeout", timeout]
        args << "--force" if force
        execute(*args)
      end

      # :running, :stopped or :not_created.
      def status(bundle)
        execute("status", bundle).stdout.strip.to_sym
      end

      # The guest's NAT IP, or nil while it has no DHCP lease yet.
      def ip(bundle)
        result = execute("ip", bundle, allowed: [EXIT_SUCCESS, EXIT_NOT_READY])
        return nil if result.exit_code == EXIT_NOT_READY
        address = result.stdout.strip
        address.empty? ? nil : address
      end

      def destroy(bundle)
        execute("destroy", bundle)
      end

      private

      def execute(*args, allowed: [EXIT_SUCCESS])
        args = args.map(&:to_s)
        @logger.debug("swiftvm #{args.join(' ')}")
        result = Vagrant::Util::Subprocess.execute(@cli, *args)
        @logger.debug("exit #{result.exit_code}: #{result.stdout.strip} #{result.stderr.strip}")
        unless allowed.include?(result.exit_code)
          raise Errors::CommandFailed,
            command: args.first,
            code: result.exit_code,
            stderr: result.stderr.strip
        end
        result
      end
    end
  end
end
