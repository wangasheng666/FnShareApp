source 'https://cdn.cocoapods.org/'

platform :ios, '17.0'
inhibit_all_warnings!

target 'FnShare' do
  # 文件浏览：SMB2 / SMB3（底层 libsmb2），纯 Swift API，async/await
  pod 'AMSMB2', '~> 3.1'
  # 播放器：VLC 内核，全格式解封装 + VideoToolbox 硬解 + 内封/外挂字幕 + 多音轨
  pod 'MobileVLCKit', '~> 3.5'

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
