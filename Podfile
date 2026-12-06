source 'https://cdn.cocoapods.org/'

platform :ios, '17.0'
inhibit_all_warnings!

target 'FnShare' do
  # 播放内核已换成 KSPlayer + FFmpegKit（Swift Package 引入，见 project.yml 与 Deps/Package.swift）
  # VLC 只保留给「挑封面」抽帧用（VLCCompat.swift / CoverPickView.swift），不再参与播放
  pod 'MobileVLCKit', '3.6.0'

  # 漫画阅读器：rar/cbr 用 UnrarKit，7z/cb7/tar/cbt 用 SWCompression
  pod 'UnrarKit', '~> 2.10'
  pod 'SWCompression', '~> 4.8'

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
