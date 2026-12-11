const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const plugin = require('../plugin/withNotificationDev');
const { configureServiceExtensionProject, serviceExtensionFiles, serviceExtensionEnabled, serviceExtensionTarget, NSE_TARGET } = plugin;
const xcode = require(require.resolve('xcode', { paths: [path.dirname(require.resolve('expo/package.json'))] }));
const projectId = '11111111-1111-4111-8111-111111111111';
const bundleIdentifier = 'com.example.app';

function fixtureProject() {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'ndev-nse-'));
  const file = path.join(directory, 'project.pbxproj');
  fs.copyFileSync(path.join(__dirname, 'fixtures/Consumer.pbxproj'), file);
  return { project: xcode.project(file).parseSync(), file };
}

function configure(project, options = {}) {
  const files = serviceExtensionFiles({ version: '2.1.0', ios: { bundleIdentifier, buildNumber: '7' } }, options);
  return configureServiceExtensionProject(project, { bundleIdentifier: `${bundleIdentifier}.${NSE_TARGET}`, files, teamId: options.teamId });
}

function extensionSettings(project) {
  const target = serviceExtensionTarget(project);
  const list = project.pbxXCConfigurationList()[target.buildConfigurationList];
  return list.buildConfigurations.map(({ value }) => project.pbxXCBuildConfigurationSection()[value].buildSettings);
}

test('service extension is on by default, opt-out and off next to OneSignal', () => {
  assert.equal(serviceExtensionEnabled({}, {}), true);
  assert.equal(serviceExtensionEnabled({}, { iosNotificationServiceExtension: false }), false);
  assert.equal(serviceExtensionEnabled({ plugins: [['onesignal-expo-plugin', {}]] }, {}), false);
  assert.equal(serviceExtensionEnabled({ plugins: ['onesignal-expo-plugin'] }, { iosNotificationServiceExtension: true }), true);
  assert.throws(() => plugin({ name: 'Test', slug: 'test' }, { projectId, iosNotificationServiceExtension: 'yes' }), /must be a boolean/);
});

test('extension subclasses the SDK service and carries app versions and the communication App Group', () => {
  const plain = serviceExtensionFiles({ version: '2.1.0', ios: { buildNumber: '7' } }, {});
  assert.match(plain['NotificationService.swift'], /final class NotificationService: NotificationDevServiceExtension.NotificationService/);
  const info = plain[`${NSE_TARGET}-Info.plist`];
  assert.match(info, /com\.apple\.usernotifications\.service/);
  assert.match(info, /\$\(PRODUCT_MODULE_NAME\)\.NotificationService/);
  assert.match(info, /<key>CFBundleShortVersionString<\/key><string>2\.1\.0<\/string>/);
  assert.match(info, /<key>CFBundleVersion<\/key><string>7<\/string>/);
  assert.doesNotMatch(info, /NotificationDevCommunicationAppGroup/);
  assert.equal(plain[`${NSE_TARGET}.entitlements`], undefined);
  const communication = serviceExtensionFiles({}, { iosCommunicationNotifications: true, iosCommunicationAppGroup: 'group.com.example' });
  assert.match(communication[`${NSE_TARGET}-Info.plist`], /<key>NotificationDevCommunicationAppGroup<\/key><string>group\.com\.example<\/string>/);
  assert.match(communication[`${NSE_TARGET}.entitlements`], /<string>group\.com\.example<\/string>/);
});

test('Xcode target is added once, embedded in and built with the app', () => {
  const { project, file } = fixtureProject();
  configure(project, { teamId: 'TEAM123' });
  configure(project, { teamId: 'TEAM123' });
  fs.writeFileSync(file, project.writeSync());
  const reparsed = xcode.project(file).parseSync();
  const targets = Object.values(reparsed.pbxNativeTargetSection()).filter(target => typeof target === 'object');
  assert.equal(targets.filter(target => target.name.replace(/"/g, '') === NSE_TARGET).length, 1);
  const app = targets.find(target => target.name.replace(/"/g, '') === 'Consumer');
  const extension = serviceExtensionTarget(reparsed);
  assert.equal(extension.productType.replace(/"/g, ''), 'com.apple.product-type.app-extension');
  assert.equal(app.dependencies.length, 1);
  const copy = Object.values(reparsed.hash.project.objects.PBXCopyFilesBuildPhase).find(phase => typeof phase === 'object');
  assert.ok(app.buildPhases.some(phase => phase.value === Object.keys(reparsed.hash.project.objects.PBXCopyFilesBuildPhase).find(key => reparsed.hash.project.objects.PBXCopyFilesBuildPhase[key] === copy)));
  assert.equal(copy.dstSubfolderSpec, 13);
  assert.equal(copy.files.length, 1);
  for (const settings of extensionSettings(reparsed)) {
    assert.equal(settings.PRODUCT_BUNDLE_IDENTIFIER, `"${bundleIdentifier}.${NSE_TARGET}"`);
    assert.equal(settings.INFOPLIST_FILE, `"${NSE_TARGET}/${NSE_TARGET}-Info.plist"`);
    assert.equal(settings.IPHONEOS_DEPLOYMENT_TARGET, '16.4');
    assert.equal(settings.APPLICATION_EXTENSION_API_ONLY, 'YES');
    assert.equal(settings.DEVELOPMENT_TEAM, 'TEAM123');
    assert.equal(settings.CODE_SIGN_ENTITLEMENTS, undefined);
  }
  // Turning on communication notifications later adds the entitlements file to the existing target.
  configure(reparsed, { iosCommunicationNotifications: true, iosCommunicationAppGroup: 'group.com.example' });
  for (const settings of extensionSettings(reparsed)) assert.equal(settings.CODE_SIGN_ENTITLEMENTS, `"${NSE_TARGET}/${NSE_TARGET}.entitlements"`);
});

test('Ruby xcodeproj reads the generated project', { skip: spawnSync('ruby', ['-e', 'require "xcodeproj"']).status !== 0 && 'xcodeproj gem unavailable' }, () => {
  const { project, file } = fixtureProject();
  configure(project);
  const directory = path.dirname(file);
  const bundle = path.join(directory, 'Consumer.xcodeproj');
  fs.mkdirSync(bundle);
  fs.writeFileSync(path.join(bundle, 'project.pbxproj'), project.writeSync());
  const script = `p = Xcodeproj::Project.open(ARGV[0]); e = p.targets.find { |t| t.name == ARGV[1] }; a = p.targets.find { |t| t.name == 'Consumer' }
    abort 'missing extension' unless e && e.product_type == 'com.apple.product-type.app-extension'
    abort 'no dependency' unless a.dependencies.map(&:target).include?(e)
    abort 'not embedded' unless a.copy_files_build_phases.flat_map(&:files).map(&:file_ref).include?(e.product_reference)
    abort 'no source' unless e.source_build_phase.files.map { |f| f.file_ref.real_path.to_s }.any? { |f| f.end_with?("#{ARGV[1]}/NotificationService.swift") }`;
  const result = spawnSync('ruby', ['-rxcodeproj', '-e', script, bundle, NSE_TARGET], { encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
});

test('EAS credentials list the extension once and keep other extensions', async () => {
  const config = plugin({ name: 'Test', slug: 'test', ios: { bundleIdentifier }, extra: { eas: { projectId: 'eas', build: { experimental: { ios: { appExtensions: [{ targetName: 'Widget', bundleIdentifier: `${bundleIdentifier}.Widget` }] } } } } } },
    { projectId, iosCommunicationNotifications: true, iosCommunicationAppGroup: 'group.com.example' });
  assert.equal(config.extra.eas.projectId, 'eas');
  assert.deepEqual(config.extra.eas.build.experimental.ios.appExtensions, [
    { targetName: 'Widget', bundleIdentifier: `${bundleIdentifier}.Widget` },
    { targetName: NSE_TARGET, bundleIdentifier: `${bundleIdentifier}.${NSE_TARGET}`, entitlements: { 'com.apple.security.application-groups': ['group.com.example'] } },
  ]);
  const disabled = plugin({ name: 'Test', slug: 'test', ios: { bundleIdentifier } }, { projectId, iosNotificationServiceExtension: false });
  assert.equal(disabled.extra?.eas, undefined);
});
