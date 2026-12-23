require "pathname"

require "vagrant-swiftvm/plugin"

module VagrantPlugins
  module SwiftVM
    lib_path = Pathname.new(File.expand_path("../vagrant-swiftvm", __FILE__))
    autoload :Action, lib_path.join("action")
    autoload :Driver, lib_path.join("driver")
    autoload :Errors, lib_path.join("errors")
    autoload :Networks, lib_path.join("networks")

    # Root of the gem, for locating locales.
    def self.source_root
      @source_root ||= Pathname.new(File.expand_path("../..", __FILE__))
    end
  end
end
