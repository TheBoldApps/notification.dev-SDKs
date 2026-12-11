const fs = require('node:fs');
const path = require('node:path');
const { AndroidConfig, createRunOncePlugin, withAndroidManifest, withDangerousMod, withEntitlementsPlist, withGradleProperties, withInfoPlist, withPodfile, withProjectBuildGradle, withXcodeProject } = require('expo/config-plugins');
const { mergeContents } = require(require.resolve('@expo/config-plugins/build/utils/generateCode', { paths: [path.dirname(require.resolve('expo/package.json'))] }));

function nativeConfiguration(options = {}) {
  if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(options.projectId ?? '')) {
    throw new Error('notification.dev: projectId must be your public project UUID');
  }
  const url = new URL(options.baseUrl ?? 'https://app.notification.dev/');
  if (url.username || url.password || url.search || url.hash || !['https:', 'http:'].includes(url.protocol) || (url.protocol === 'http:' && options.allowHttp !== true)) {
    throw new Error('notification.dev: use HTTPS, or explicitly enable allowHttp for an HTTP API URL');
  }
  for (const key of ['allowHttp', 'displayInForeground', 'loggingEnabled', 'iosLiveActivities', 'iosCommunicationNotifications', 'iosNotificationServiceExtension']) {
    if (options[key] !== undefined && typeof options[key] !== 'boolean') throw new Error(`notification.dev: ${key} must be a boolean`);
  }
  if (options.iosCommunicationAppGroup !== undefined && (typeof options.iosCommunicationAppGroup !== 'string' || !/^group\.[A-Za-z0-9][A-Za-z0-9.-]{0,248}$/.test(options.iosCommunicationAppGroup))) {
    throw new Error('notification.dev: iosCommunicationAppGroup must be a valid group.* App Group identifier');
  }
  if (options.iosCommunicationNotifications === true && !options.iosCommunicationAppGroup) {
    throw new Error('notification.dev: communication notifications require iosCommunicationAppGroup for account-safe extension processing');
  }
  for (const key of ['androidChannelId', 'androidChannelName']) {
    if (options[key] !== undefined && (typeof options[key] !== 'string' || !options[key].trim())) throw new Error(`notification.dev: ${key} must be a nonempty string`);
  }
  if (options.iosApnsEnvironment !== undefined && !['sandbox', 'production'].includes(options.iosApnsEnvironment)) {
    throw new Error('notification.dev: iosApnsEnvironment must be sandbox or production');
  }
  return {
    ...(options.iosApnsEnvironment ? { iosApnsEnvironment: options.iosApnsEnvironment } : {}),
    projectId: options.projectId,
    baseUrl: url.toString(),
    androidSmallIcon: 'ic_notification_dev',
    androidChannelId: options.androidChannelId ?? 'notification_dev',
    androidChannelName: options.androidChannelName ?? 'Notifications',
    displayInForeground: options.displayInForeground ?? true,
    allowHttp: options.allowHttp ?? false,
    loggingEnabled: options.loggingEnabled ?? false,
  };
}

function configurePodfile(contents) {
  return mergeContents({
    tag: 'notification-dev-spm', src: contents,
    newSrc: `    require File.join(File.dirname(Pod::Executable.execute_command('node', ['--print', "require.resolve('@notification.dev/expo/package.json')"]).strip), 'plugin', 'with_spm.rb')\n    NotificationDevExpo.install_swift_package(installer)`,
    anchor: /post_install do \|installer\|/, offset: 1, comment: '#',
  }).contents;
}

function configureKotlinGradle(contents) {
  // SDK 58 reads android.kotlinVersion directly; SDK 57 needs a pinned classpath.
  if (/def kotlinVersion = findProperty\(['"]android.kotlinVersion['"]\)/.test(contents)) return contents;
  return mergeContents({
    tag: 'notification-dev-kotlin', src: contents,
    newSrc: "    classpath('org.jetbrains.kotlin:kotlin-gradle-plugin:2.3.20')",
    anchor: /classpath\(['"]org.jetbrains.kotlin:kotlin-gradle-plugin['"]\)/,
    offset: 1, comment: '//',
  }).contents;
}

// Must match EXTENSION_TARGET in plugin/with_spm.rb, which links the extension's Swift package product.
const NSE_TARGET = 'NotificationDevNotificationService';
const NSE_SOURCE = 'NotificationService.swift';
const NSE_INFO_PLIST = `${NSE_TARGET}-Info.plist`;
const NSE_ENTITLEMENTS = `${NSE_TARGET}.entitlements`;
const NSE_DEPLOYMENT_TARGET = '16.4';

/** The extension is on by default. OneSignal's plugin embeds its own, and iOS runs only one per app. */
function serviceExtensionEnabled(config, options) {
  if (options.iosNotificationServiceExtension !== undefined) return options.iosNotificationServiceExtension;
  return !(config.plugins ?? []).some(plugin => (Array.isArray(plugin) ? plugin[0] : plugin) === 'onesignal-expo-plugin');
}

function xml(value) {
  return String(value).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
}

/** Files of the generated Notification Service Extension, keyed by name. */
function serviceExtensionFiles(config, options) {
  const appGroup = options.iosCommunicationNotifications === true ? options.iosCommunicationAppGroup : undefined;
  const files = {
    [NSE_SOURCE]: `// Generated by @notification.dev/expo. Shows notification images and buttons on iOS.
import NotificationDevServiceExtension

final class NotificationService: NotificationDevServiceExtension.NotificationService, @unchecked Sendable {}
`,
    [NSE_INFO_PLIST]: `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>$(DEVELOPMENT_LANGUAGE)</string>
  <key>CFBundleDisplayName</key><string>${NSE_TARGET}</string>
  <key>CFBundleExecutable</key><string>$(EXECUTABLE_NAME)</string>
  <key>CFBundleIdentifier</key><string>$(PRODUCT_BUNDLE_IDENTIFIER)</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>$(PRODUCT_NAME)</string>
  <key>CFBundlePackageType</key><string>XPC!</string>
  <key>CFBundleShortVersionString</key><string>${xml(config.version ?? '1.0.0')}</string>
  <key>CFBundleVersion</key><string>${xml(config.ios?.buildNumber ?? '1')}</string>
  <key>NSExtension</key>
  <dict>
    <key>NSExtensionPointIdentifier</key><string>com.apple.usernotifications.service</string>
    <key>NSExtensionPrincipalClass</key><string>$(PRODUCT_MODULE_NAME).NotificationService</string>
  </dict>${appGroup ? `
  <key>NotificationDevCommunicationAppGroup</key><string>${xml(appGroup)}</string>` : ''}
</dict>
</plist>
`,
  };
  if (appGroup) {
    files[NSE_ENTITLEMENTS] = `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>com.apple.security.application-groups</key>
  <array><string>${xml(appGroup)}</string></array>
</dict>
</plist>
`;
  }
  return files;
}

function serviceExtensionBundleIdentifier(config) {
  const bundleIdentifier = config.ios?.bundleIdentifier;
  if (!bundleIdentifier) throw new Error('notification.dev: set ios.bundleIdentifier, or disable iosNotificationServiceExtension');
  return `${bundleIdentifier}.${NSE_TARGET}`;
}

/** The extension's PBXNativeTarget; names are quoted until the project is written and parsed again. */
function serviceExtensionTarget(project) {
  return Object.values(project.pbxNativeTargetSection())
    .find(target => typeof target === 'object' && String(target.name).replace(/^"|"$/g, '') === NSE_TARGET);
}

/** Adds the extension target once (idempotent), embedded in and built with the app; refreshes its settings. */
function configureServiceExtensionProject(project, { bundleIdentifier, files, teamId }) {
  if (!serviceExtensionTarget(project)) {
    const objects = project.hash.project.objects;
    objects.PBXTargetDependency ??= {};
    objects.PBXContainerItemProxy ??= {};
    const group = project.addPbxGroup(Object.keys(files), NSE_TARGET, NSE_TARGET);
    project.addToPbxGroup(group.uuid, project.getFirstProject().firstProject.mainGroup);
    const target = project.addTarget(NSE_TARGET, 'app_extension', NSE_TARGET, bundleIdentifier);
    project.addBuildPhase([NSE_SOURCE], 'PBXSourcesBuildPhase', 'Sources', target.uuid);
    project.addBuildPhase([], 'PBXResourcesBuildPhase', 'Resources', target.uuid);
    project.addBuildPhase([], 'PBXFrameworksBuildPhase', 'Frameworks', target.uuid);
  }
  const target = serviceExtensionTarget(project);
  const list = project.pbxXCConfigurationList()[target.buildConfigurationList];
  const configurations = project.pbxXCBuildConfigurationSection();
  for (const { value } of list.buildConfigurations) {
    const settings = configurations[value].buildSettings;
    Object.assign(settings, {
      APPLICATION_EXTENSION_API_ONLY: 'YES',
      CODE_SIGN_STYLE: 'Automatic',
      INFOPLIST_FILE: `"${NSE_TARGET}/${NSE_INFO_PLIST}"`,
      IPHONEOS_DEPLOYMENT_TARGET: NSE_DEPLOYMENT_TARGET,
      PRODUCT_BUNDLE_IDENTIFIER: `"${bundleIdentifier}"`,
      SWIFT_VERSION: '5.0',
      TARGETED_DEVICE_FAMILY: '"1,2"',
    });
    if (files[NSE_ENTITLEMENTS]) settings.CODE_SIGN_ENTITLEMENTS = `"${NSE_TARGET}/${NSE_ENTITLEMENTS}"`;
    else delete settings.CODE_SIGN_ENTITLEMENTS;
    if (teamId) settings.DEVELOPMENT_TEAM = teamId;
  }
  return project;
}

/** EAS Build manages signing for extension targets it is told about. */
function withServiceExtensionCredentials(config, bundleIdentifier, appGroup) {
  const ios = config.extra?.eas?.build?.experimental?.ios ?? {};
  const appExtensions = (ios.appExtensions ?? []).filter(extension => extension.targetName !== NSE_TARGET);
  appExtensions.push({
    targetName: NSE_TARGET, bundleIdentifier,
    entitlements: appGroup ? { 'com.apple.security.application-groups': [appGroup] } : {},
  });
  const extra = config.extra ?? {};
  config.extra = { ...extra, eas: { ...extra.eas, build: { ...extra.eas?.build, experimental: {
    ...extra.eas?.build?.experimental, ios: { ...ios, appExtensions },
  } } } };
  return config;
}

function withServiceExtension(config, options) {
  const appGroup = options.iosCommunicationNotifications === true ? options.iosCommunicationAppGroup : undefined;
  // Prebuild may still ask for the bundle ID; mods below read the final value.
  if (config.ios?.bundleIdentifier) config = withServiceExtensionCredentials(config, serviceExtensionBundleIdentifier(config), appGroup);
  config = withDangerousMod(config, ['ios', async config => {
    const directory = path.join(config.modRequest.platformProjectRoot, NSE_TARGET);
    await fs.promises.mkdir(directory, { recursive: true });
    await fs.promises.rm(path.join(directory, NSE_ENTITLEMENTS), { force: true });
    for (const [name, contents] of Object.entries(serviceExtensionFiles(config, options))) {
      await fs.promises.writeFile(path.join(directory, name), contents);
    }
    return config;
  }]);
  return withXcodeProject(config, config => {
    configureServiceExtensionProject(config.modResults, {
      bundleIdentifier: serviceExtensionBundleIdentifier(config),
      files: serviceExtensionFiles(config, options),
      teamId: config.ios?.appleTeamId,
    });
    return config;
  });
}

function withNotificationDev(config, options = {}) {
  const native = nativeConfiguration(options);
  // Both providers claim notification callbacks/services; v1 has exclusive ownership.
  const projectRoot = config._internal?.projectRoot;
  if (projectRoot) {
    const dependencies = JSON.parse(fs.readFileSync(path.join(projectRoot, 'package.json'), 'utf8'));
    const installed = { ...dependencies.dependencies, ...dependencies.devDependencies };
    if (installed['expo-notifications'] || installed['@react-native-firebase/messaging']) {
      throw new Error('notification.dev automatic integration cannot be combined with expo-notifications or @react-native-firebase/messaging');
    }
  }
  config = AndroidConfig.Permissions.withPermissions(config, ['android.permission.POST_NOTIFICATIONS']);
  config = withGradleProperties(config, config => {
    const key = 'android.kotlinVersion';
    const existing = config.modResults.find(item => item.type === 'property' && item.key === key);
    if (existing && existing.value !== '2.3.20') {
      throw new Error('notification.dev: the released Android SDK requires android.kotlinVersion=2.3.20; remove the conflicting Kotlin override');
    }
    if (!existing) config.modResults.push({ type: 'property', key, value: '2.3.20' });
    return config;
  });
  config = withProjectBuildGradle(config, config => {
    config.modResults.contents = configureKotlinGradle(config.modResults.contents);
    return config;
  });
  config = withAndroidManifest(config, config => {
    const app = AndroidConfig.Manifest.getMainApplicationOrThrow(config.modResults);
    app['meta-data'] ??= [];
    const name = 'dev.notification.expo.CONFIG';
    app['meta-data'] = app['meta-data'].filter(item => item.$['android:name'] !== name);
    app['meta-data'].push({ $: { 'android:name': name, 'android:value': JSON.stringify(native) } });
    if (native.allowHttp) app.$['android:usesCleartextTraffic'] = 'true';
    return config;
  });
  config = withDangerousMod(config, ['android', async config => {
    const res = path.join(config.modRequest.platformProjectRoot, 'app/src/main/res');
    await fs.promises.mkdir(path.join(res, 'drawable'), { recursive: true });
    await fs.promises.mkdir(path.join(res, 'raw'), { recursive: true });
    const vector = path.join(res, 'drawable/ic_notification_dev.xml');
    const png = path.join(res, 'drawable/ic_notification_dev.png');
    if (options.androidIcon) {
      if (path.extname(options.androidIcon).toLowerCase() !== '.png') throw new Error('notification.dev: androidIcon must be a monochrome transparent PNG');
      await fs.promises.copyFile(path.resolve(config.modRequest.projectRoot, options.androidIcon), png);
      await fs.promises.rm(vector, { force: true });
    } else {
      await fs.promises.writeFile(vector, '<vector xmlns:android="http://schemas.android.com/apk/res/android" android:width="24dp" android:height="24dp" android:viewportWidth="24" android:viewportHeight="24"><path android:fillColor="#FFFFFFFF" android:pathData="M12,22a2,2 0,0 0,2 -2h-4a2,2 0,0 0,2 2M18,16v-5a6,6 0,0 0,-5 -5.91V4a1,1 0,0 0,-2 0v1.09A6,6 0,0 0,6 11v5l-2,2v1h16v-1z"/></vector>');
      await fs.promises.rm(png, { force: true });
    }
    await fs.promises.writeFile(path.join(res, 'raw/notification_dev_keep.xml'), '<resources xmlns:tools="http://schemas.android.com/tools" tools:keep="@drawable/ic_notification_dev" />');
    return config;
  }]);
  config = withInfoPlist(config, config => {
    config.modResults.NotificationDev = native;
    if (options.iosLiveActivities === true) config.modResults.NSSupportsLiveActivities = true;
    if (options.iosCommunicationNotifications === true) {
      config.modResults.NotificationDevCommunicationAppGroup = options.iosCommunicationAppGroup;
      const types = config.modResults.NSUserActivityTypes ?? [];
      if (!Array.isArray(types) || types.some(type => typeof type !== 'string')) throw new Error('notification.dev: NSUserActivityTypes must be an array of strings');
      config.modResults.NSUserActivityTypes = [...new Set([...types, 'INSendMessageIntent'])];
    }
    if (native.allowHttp) {
      config.modResults.NSAppTransportSecurity = { ...config.modResults.NSAppTransportSecurity, NSAllowsArbitraryLoads: true };
    }
    return config;
  });
  config = withEntitlementsPlist(config, config => {
    config.modResults['aps-environment'] ??= 'development';
    if (options.iosCommunicationNotifications === true) {
      config.modResults['com.apple.developer.usernotifications.communication'] = true;
      const groups = config.modResults['com.apple.security.application-groups'] ?? [];
      if (!Array.isArray(groups) || groups.some(group => typeof group !== 'string')) throw new Error('notification.dev: App Groups entitlement must be an array of strings');
      config.modResults['com.apple.security.application-groups'] = [...new Set([...groups, options.iosCommunicationAppGroup])];
    }
    return config;
  });
  // Buttons on notifications that arrive in the background, and images, need the extension.
  if (serviceExtensionEnabled(config, options)) config = withServiceExtension(config, options);
  return withPodfile(config, config => {
    config.modResults.contents = configurePodfile(config.modResults.contents);
    return config;
  });
}

module.exports = createRunOncePlugin(withNotificationDev, '@notification.dev/expo', require('../package.json').version);
module.exports.nativeConfiguration = nativeConfiguration;
module.exports.configurePodfile = configurePodfile;
module.exports.configureKotlinGradle = configureKotlinGradle;
module.exports.configureServiceExtensionProject = configureServiceExtensionProject;
module.exports.serviceExtensionFiles = serviceExtensionFiles;
module.exports.serviceExtensionEnabled = serviceExtensionEnabled;
module.exports.serviceExtensionTarget = serviceExtensionTarget;
module.exports.NSE_TARGET = NSE_TARGET;
