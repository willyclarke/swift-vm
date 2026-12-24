module VagrantPlugins
  module SwiftVM
    module Errors
      class SwiftVMError < Vagrant::Errors::VagrantError
        error_namespace("vagrant_swiftvm.errors")
      end

      class MacOSRequired < SwiftVMError
        error_key(:macos_required)
      end

      class CLINotFound < SwiftVMError
        error_key(:cli_not_found)
      end

      class CLITooOld < SwiftVMError
        error_key(:cli_too_old)
      end

      class CommandFailed < SwiftVMError
        error_key(:command_failed)
      end

      class IPTimeout < SwiftVMError
        error_key(:ip_timeout)
      end

      class NetworkConfig < SwiftVMError
        error_key(:network_config)
      end

      class GuestNetworksUnsupported < SwiftVMError
        error_key(:guest_networks_unsupported)
      end
    end
  end
end
