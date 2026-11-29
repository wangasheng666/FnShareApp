source 'https://cdn.cocoapods.org/'

platform :ios, '17.0'
inhibit_all_warnings!

target 'FnShare' do
  # 播放器：VLC 内核，全格式解封装 + VideoToolbox 硬解 + 内封/外挂字幕 + 多音轨
  # SMB 库（AMSMB2）改由 Swift Package Manager 引入，见 project.yml
  pod 'MobileVLCKit', '4.0.0a2'

  use_frameworks! :linkage => :static
end

post_install do |installer|
  installer.pods_project.targets.each do |t|
    t.build_configurations.each do |c|
      c.build_settings['ARCHS[sdk=iphonesimulator*]'] = 'arm64 x86_64'
      c.build_settings['ENABLE_BITCODE'] = 'NO'
      c.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '17.0'
    end
  end
end
