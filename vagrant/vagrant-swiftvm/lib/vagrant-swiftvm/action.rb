require "pathname"
require "vagrant/action/builder"

module VagrantPlugins
  module SwiftVM
    # Action chains (docs/vagrant-provider-spec.md, section 7.4). Classes from
    # Vagrant::Action::Builtin do the generic work; the ones in action/ call swiftvm.
    module Action
      include Vagrant::Action::Builtin

      def self.action_up
        Vagrant::Action::Builder.new.tap do |b|
          b.use ConfigValidate
          b.use CheckCLI
          b.use HandleBox
          b.use Call, IsState, :not_created do |env, b1|
            b1.use Create if env[:result]
          end
          b.use action_start
        end
      end

      # Boot a created machine, or just provision if it is already running
      # (a second `vagrant up` is a no-op unless --provision is given).
      def self.action_start
        Vagrant::Action::Builder.new.tap do |b|
          b.use Call, IsState, :running do |env, b1|
            if env[:result]
              b1.use Message, I18n.t("vagrant_swiftvm.already_running")
              b1.use Provision
              next
            end

            b1.use CheckCLI
            # Provision and SyncedFolders wrap the rest: they act after boot.
            b1.use Provision
            b1.use SyncedFolderCleanup
            b1.use SyncedFolders
            b1.use PrepareNetworks
            b1.use Configure
            b1.use Start
            b1.use WaitForIP
            b1.use WaitForCommunicator, [:running]
            b1.use GrowGuestDisk
            b1.use ConfigureGuestNetworks
            b1.use SetHostname
          end
        end
      end

      def self.action_halt
        Vagrant::Action::Builder.new.tap do |b|
          b.use ConfigValidate
          b.use Call, IsState, :not_created do |env, b1|
            if env[:result]
              b1.use Message, I18n.t("vagrant_swiftvm.not_created")
              next
            end

            # Shut down over SSH first; `vagrant halt -f` skips straight to Stop.
            b1.use Call, GracefulHalt, :stopped, :running do |env2, b2|
              b2.use Stop unless env2[:result]
            end
          end
        end
      end

      def self.action_reload
        Vagrant::Action::Builder.new.tap do |b|
          b.use ConfigValidate
          b.use Call, IsState, :not_created do |env, b1|
            if env[:result]
              b1.use Message, I18n.t("vagrant_swiftvm.not_created")
              next
            end

            b1.use action_halt
            b1.use action_start
          end
        end
      end

      def self.action_destroy
        Vagrant::Action::Builder.new.tap do |b|
          b.use Call, IsState, :not_created do |env, b1|
            if env[:result]
              b1.use Message, I18n.t("vagrant_swiftvm.not_created")
              next
            end

            b1.use Call, DestroyConfirm do |env2, b2|
              if !env2[:result]
                b2.use Message, I18n.t("vagrant_swiftvm.will_not_destroy")
                next
              end

              b2.use ConfigValidate
              b2.use ProvisionerCleanup, :before
              b2.use Stop, force: true
              b2.use Destroy
              b2.use SyncedFolderCleanup
            end
          end
        end
      end

      def self.action_provision
        Vagrant::Action::Builder.new.tap do |b|
          b.use ConfigValidate
          b.use Call, IsState, :running do |env, b1|
            if !env[:result]
              b1.use Message, I18n.t("vagrant_swiftvm.not_running")
              next
            end
            b1.use Provision
          end
        end
      end

      def self.action_ssh
        Vagrant::Action::Builder.new.tap do |b|
          b.use ConfigValidate
          b.use Call, IsState, :running do |env, b1|
            raise Vagrant::Errors::VMNotRunningError if !env[:result]
            b1.use SSHExec
          end
        end
      end

      def self.action_ssh_run
        Vagrant::Action::Builder.new.tap do |b|
          b.use ConfigValidate
          b.use Call, IsState, :running do |env, b1|
            raise Vagrant::Errors::VMNotRunningError if !env[:result]
            b1.use SSHRun
          end
        end
      end

      action_root = Pathname.new(File.expand_path("../action", __FILE__))
      autoload :CheckCLI, action_root.join("check_cli")
      autoload :Configure, action_root.join("configure")
      autoload :GrowGuestDisk, action_root.join("grow_guest_disk")
      autoload :ConfigureGuestNetworks, action_root.join("configure_guest_networks")
      autoload :PrepareNetworks, action_root.join("prepare_networks")
      autoload :Create, action_root.join("create")
      autoload :Destroy, action_root.join("destroy")
      autoload :Start, action_root.join("start")
      autoload :Stop, action_root.join("stop")
      autoload :WaitForIP, action_root.join("wait_for_ip")
    end
  end
end
