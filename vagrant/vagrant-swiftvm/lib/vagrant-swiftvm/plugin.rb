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

      def self.init!
        return if defined?(@_init)
        I18n.load_path << File.expand_path("../../../locales/en.yml", __FILE__)
        I18n.reload!
        @_init = true
      end
    end
  end
end
