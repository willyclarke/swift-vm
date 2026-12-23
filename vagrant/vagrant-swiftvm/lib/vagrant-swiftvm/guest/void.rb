module VagrantPlugins
  module SwiftVM
    module Guest
      # Void Linux, which Vagrant itself only knows as generic Linux.
      class Void < Vagrant.plugin("2", :guest)
        def detect?(machine)
          machine.communicate.test("grep -qsE '^ID=\"?void\"?$' /etc/os-release")
        end
      end
    end
  end
end
