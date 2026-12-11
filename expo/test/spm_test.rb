require 'minitest/autorun'
require 'tmpdir'
require_relative '../plugin/with_spm'

class SwiftPackageIntegrationTest < Minitest::Test
  def test_local_override_replaces_release_reference_without_duplicate_products
    Dir.mktmpdir do |directory|
      original = ENV['NOTIFICATION_DEV_SWIFT_PACKAGE_PATH']
      ENV.delete('NOTIFICATION_DEV_SWIFT_PACKAGE_PATH')
      project = Xcodeproj::Project.new(File.join(directory, 'Consumer.xcodeproj'))
      target = project.new_target(:application, 'Consumer', :ios, '16.4')
      NotificationDevExpo.attach(project, target)
      File.write(File.join(directory, 'Package.swift'), '// local fixture')
      ENV['NOTIFICATION_DEV_SWIFT_PACKAGE_PATH'] = directory
      2.times { NotificationDevExpo.attach(project, target) }
      assert_equal 1, project.root_object.package_references.size
      assert_equal directory, project.root_object.package_references.first.relative_path
      assert_empty target.package_product_dependencies
    ensure
      ENV['NOTIFICATION_DEV_SWIFT_PACKAGE_PATH'] = original
    end
  end

  def test_release_dependency_survives_save_and_repeated_installation
    Dir.mktmpdir do |directory|
      project = Xcodeproj::Project.new(File.join(directory, 'Consumer.xcodeproj'))
      target = project.new_target(:application, 'Consumer', :ios, '16.4')
      2.times { NotificationDevExpo.attach(project, target) }
      project.save
      reopened = Xcodeproj::Project.open(project.path)
      assert_equal 1, reopened.root_object.package_references.size
      reference = reopened.root_object.package_references.first
      assert_equal NotificationDevExpo::URL, reference.repositoryURL
      assert_equal({ 'kind' => 'exactVersion', 'version' => '0.7.0' }, reference.requirement)
      target = reopened.targets.first
      assert_equal 0, target.package_product_dependencies.size
      assert_equal 0, target.frameworks_build_phase.files.count { |file| file.product_ref }
      assert_includes target.build_configurations.first.build_settings['EXCLUDED_ARCHS[sdk=iphonesimulator*]'], 'x86_64'
    end
  end

  def test_service_extension_links_only_the_extension_product_once
    Dir.mktmpdir do |directory|
      original = ENV['NOTIFICATION_DEV_SWIFT_PACKAGE_PATH']
      ENV.delete('NOTIFICATION_DEV_SWIFT_PACKAGE_PATH')
      project = Xcodeproj::Project.new(File.join(directory, 'Consumer.xcodeproj'))
      target = project.new_target(:application, 'Consumer', :ios, '16.4')
      extension = project.new_target(:app_extension, NotificationDevExpo::EXTENSION_TARGET, :ios, '16.4')
      2.times { NotificationDevExpo.attach(project, target) }
      project.save
      reopened = Xcodeproj::Project.open(project.path)
      extension = reopened.targets.find { |candidate| candidate.name == NotificationDevExpo::EXTENSION_TARGET }
      assert_equal [NotificationDevExpo::EXTENSION_PRODUCT], extension.package_product_dependencies.map(&:product_name)
      assert_equal reopened.root_object.package_references.first, extension.package_product_dependencies.first.package
      assert_equal 1, extension.frameworks_build_phase.files.count { |file| file.product_ref }
      assert_empty reopened.targets.first.package_product_dependencies

      # Switching to a local package moves the extension's product to it.
      File.write(File.join(directory, 'Package.swift'), '// local fixture')
      ENV['NOTIFICATION_DEV_SWIFT_PACKAGE_PATH'] = directory
      NotificationDevExpo.attach(reopened, reopened.targets.first)
      assert_equal 1, reopened.root_object.package_references.size
      assert_equal directory, extension.package_product_dependencies.first.package.relative_path
    ensure
      ENV['NOTIFICATION_DEV_SWIFT_PACKAGE_PATH'] = original
    end
  end
end
