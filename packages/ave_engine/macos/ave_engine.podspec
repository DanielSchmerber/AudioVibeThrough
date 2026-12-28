Pod::Spec.new do |s|
  s.name             = 'ave_engine'
  s.version          = '0.0.1'
  s.summary          = 'AudioVibeThrough native audio engine (miniaudio + UDP).'
  s.homepage         = 'https://github.com/DanielSchmerber/AudioVibeThrough'
  s.license          = { :file => '../LICENSE' }
  s.author           = 'AudioVibeThrough'
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*'
  s.dependency 'FlutterMacOS'
  s.platform         = :osx, '10.14'
  s.frameworks       = 'CoreFoundation', 'CoreAudio', 'AudioToolbox', 'IOKit'
  # Audio code should be optimised even in debug builds.
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'GCC_OPTIMIZATION_LEVEL' => '2' }
end
