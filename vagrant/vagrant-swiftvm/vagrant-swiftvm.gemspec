require_relative "lib/vagrant-swiftvm/version"

Gem::Specification.new do |spec|
  spec.name          = "vagrant-swiftvm"
  spec.version       = VagrantPlugins::SwiftVM::VERSION
  spec.summary       = "Vagrant provider for SwiftVM (Apple Virtualization framework)"
  spec.description   = "Runs Vagrant machines as SwiftVM bundles through the swiftvm " \
                       "command-line tool, on Apple's Virtualization framework."
  spec.authors       = ["Willy Clarke"]
  spec.license       = "MIT"
  spec.required_ruby_version = ">= 3.0"

  spec.files         = Dir["lib/**/*.rb", "locales/*.yml", "README.md"]
  spec.require_paths = ["lib"]
end
