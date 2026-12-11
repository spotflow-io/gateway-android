require 'json'

package = JSON.parse(File.read(File.join(__dir__, 'package.json')))

# The iOS module: RNSpotflowGateway.mm and its Swift bridge, compiled together with the gateway's Swift
# sources, which `pnpm bundle-ios` copies into ios/gateway from the repository's ios/.
Pod::Spec.new do |s|
  s.name         = 'SpotflowReactNativeBleGateway'
  s.version      = package['version']
  s.summary      = package['description']
  s.homepage     = 'https://github.com/spotflow-io/mobile-gateway'
  s.license      = { :type => package['license'], :file => 'LICENSE.md' }
  s.authors      = 'Spotflow'
  s.platforms    = { :ios => '15.1' }
  s.source       = { :git => 'https://github.com/spotflow-io/mobile-gateway.git', :tag => "react-native-v#{s.version}" }

  s.source_files = 'ios/**/*.{mm,swift}'
  s.swift_version = '6.0'
  s.frameworks = 'CoreBluetooth', 'Network', 'Security'
  s.libraries = 'sqlite3'

  # The version the Swift package builds with (Package.swift). Its MqttCocoaAsyncSocket dependency
  # defines no module: apps that link pods statically declare
  # `pod 'MqttCocoaAsyncSocket', :modular_headers => true` (see the README).
  s.dependency 'CocoaMQTT', '~> 2.4.2'

  install_modules_dependencies(s)
end
