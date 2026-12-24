begin
  require "vagrant"
rescue LoadError
  raise "The vagrant-swiftvm plugin must be run within Vagrant."
end

module VagrantPlugins
  module SwiftVM
    class Plugin < Vagrant.plugin("2")
      name "SwiftVM provider"
      description <<-DESC
      Runs machines with SwiftVM on Apple's Virtualization framework, through
      the swiftvm command-line tool.
      DESC

      config(:swiftvm, :provider) do
        require_relative "config"
        init!
        Config
      end

      provider(:swiftvm, box_optional: false, parallel: false) do
        require_relative "provider"
        init!
        Provider
      end

      # Void Linux as a guest of its own, so it can have capabilities that
      # generic Linux lacks. All of Vagrant's Linux capabilities still apply.
      guest(:void, :linux) do
        require_relative "guest/void"
        init!
        Guest::Void
      end

      guest_capability(:void, :configure_networks) do
        require "ipaddr"
        require_relative "cap/configure_networks"
        Cap::ConfigureNetworks
      end

      # For every Linux guest: it only needs util-linux and the file system's tools.
      guest_capability(:linux, :grow_root_filesystem) do
        require_relative "cap/grow_root_filesystem"
        Cap::GrowRootFilesystem
      end

      def self.init!
        return if defined?(@_init)
        I18n.load_path << File.expand_path("../../../locales/en.yml", __FILE__)
        I18n.reload!
        @_init = true
      end
    end
  end
end
