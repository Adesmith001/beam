require 'xcodeproj'

temp = ENV.fetch('RUNNER_TEMP')
team = ENV.fetch('TEAM_ID')
profiles = {
  'Runner' => Xcodeproj::Plist.read_from_path("#{temp}/APP.plist").fetch('UUID'),
  'ShareExtension' => Xcodeproj::Plist.read_from_path("#{temp}/SHARE.plist").fetch('UUID'),
}
project = Xcodeproj::Project.open('app/ios/Runner.xcodeproj')
project.targets.each do |target|
  next unless profiles.key?(target.name)

  target.build_configurations.each do |config|
    next unless config.name == 'Release'

    config.build_settings['CODE_SIGN_STYLE'] = 'Manual'
    config.build_settings['DEVELOPMENT_TEAM'] = team
    config.build_settings['CODE_SIGN_IDENTITY[sdk=iphoneos*]'] = 'Apple Distribution'
    config.build_settings['PROVISIONING_PROFILE_SPECIFIER'] = profiles.fetch(target.name)
  end
end
project.save
system('/usr/libexec/PlistBuddy', '-c', 'Set :aps-environment production', 'app/ios/Runner/Runner.entitlements', exception: true)

Xcodeproj::Plist.write_to_path({
  'method' => 'app-store-connect',
  'teamID' => team,
  'signingStyle' => 'manual',
  'provisioningProfiles' => {
    'com.adesmith001.beam' => profiles.fetch('Runner'),
    'com.adesmith001.beam.ShareExtension' => profiles.fetch('ShareExtension'),
  },
}, "#{temp}/beam-export.plist")
