#!/usr/bin/env ruby
# frozen_string_literal: true

require "open3"
require "fileutils"
require "pathname"
require "rbconfig"
require "rexml/document"
require "rexml/xpath"
# Use the pinned version even when CocoaPods has installed a newer one.
gem "xcodeproj", "1.27.0"
require "xcodeproj"

ROOT = Pathname.new(__dir__).join("..").expand_path
GENERATOR = ROOT.join("scripts/generate_project.rb")
PROJECT_PATH = ROOT.join("CatRobot.xcodeproj")
PBXPROJ_PATH = PROJECT_PATH.join("project.pbxproj")
SCHEME_PATH = PROJECT_PATH.join("xcshareddata/xcschemes/CatRobot.xcscheme")
APP_PROBE_ROOT = ROOT.join("CaRot/ProjectGeneratorContractProbe")
TEST_PROBE_ROOT = ROOT.join("CatRobotTests/ProjectGeneratorContractProbe")
APP_PROBE_PATHS = [
  APP_PROBE_ROOT.join("Zebra.swift"),
  APP_PROBE_ROOT.join("Nested/Middle.swift"),
  APP_PROBE_ROOT.join("Aardvark.swift")
].freeze
TEST_PROBE_PATHS = [
  TEST_PROBE_ROOT.join("Zulu.swift"),
  TEST_PROBE_ROOT.join("Nested/Omega.swift"),
  TEST_PROBE_ROOT.join("Alpha.swift")
].freeze

def assert(condition, message)
  abort("FAIL: #{message}") unless condition
end

def run_generator!
  stdout, stderr, status = Open3.capture3(
    RbConfig.ruby,
    GENERATOR.to_s,
    chdir: ROOT.to_s
  )
  abort("FAIL: generator exited #{status.exitstatus}\n#{stdout}#{stderr}") unless status.success?
end

def write_probe_sources(paths)
  paths.each do |path|
    FileUtils.mkdir_p(path.dirname)
    path.write("// Project generator contract probe\n")
  end
end

def probe_source_paths(target, probe_root)
  probe_prefix = "#{probe_root.basename}/"

  target.source_build_phase.files_references.map do |reference|
    path = reference.path
    path if path&.start_with?(probe_prefix)
  end.compact
end

def with_probe_sources
  write_probe_sources(APP_PROBE_PATHS)
  write_probe_sources(TEST_PROBE_PATHS)
  yield
ensure
  FileUtils.rm_rf(APP_PROBE_ROOT)
  FileUtils.rm_rf(TEST_PROBE_ROOT)
  run_generator!
end

assert(GENERATOR.file?, "scripts/generate_project.rb is missing")

run_generator!
assert(PBXPROJ_PATH.file?, "generated project.pbxproj is missing")
assert(SCHEME_PATH.file?, "generated shared scheme is missing")

info = Xcodeproj::Plist.read_from_path(ROOT.join("CaRot/Resources/Info.plist").to_s)
assert(info["NSLocalNetworkUsageDescription"] == "返事に使う Hermes の接続先が同じネットワーク上にあるときに、その接続先へ HTTPS で接続します。開発用の診断では、同じネットワーク上の Mac にある検証用 relay へ接続します。", "the explicit Info.plist must carry the Hermes local network description")
assert(info["NSCameraUsageDescription"] == "顔の向きはiPhone内で判定します。「これを見て」などの依頼に答えるため、前面カメラの写真を1枚、設定したHermesに送ります。", "camera prompt explains on-device face processing and the requested photo sent to Hermes")
reason = info["NSBluetoothAlwaysUsageDescription"]
assert(reason.is_a?(String) && !reason.strip.empty?, "Bluetooth usage description is missing")
assert(!info.key?("UIBackgroundModes"), "the robot link must remain foreground-only")

project = Xcodeproj::Project.open(PROJECT_PATH.to_s)
targets = project.targets.to_h { |target| [target.name, target] }
assert(targets.keys.sort == %w[CaRotWidgets CatRobot CatRobotTests], "expected exactly the CatRobot, CatRobotTests and CaRotWidgets targets")

app = targets.fetch("CatRobot")
tests = targets.fetch("CatRobotTests")
widget = targets.fetch("CaRotWidgets")
assert(app.product_type == "com.apple.product-type.application", "CatRobot is not an app target")
assert(tests.product_type == "com.apple.product-type.bundle.unit-test", "CatRobotTests is not a unit-test target")
assert(tests.dependencies.any? { |dependency| dependency.target == app }, "CatRobotTests does not depend on CatRobot")
assert(
  app.resources_build_phase.files_references.any? { |reference| reference.path == "Assets.xcassets" },
  "Assets.xcassets is not in the app resources phase"
)

common_settings = {
  "CODE_SIGN_STYLE" => "Automatic",
  "DEVELOPMENT_TEAM" => "VUB4VP6453",
  "IPHONEOS_DEPLOYMENT_TARGET" => "27.0",
  "SUPPORTED_PLATFORMS" => "iphoneos iphonesimulator",
  "SUPPORTS_MACCATALYST" => "NO",
  "SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD" => "NO",
  "SWIFT_STRICT_CONCURRENCY" => "complete",
  "SWIFT_VERSION" => "6.0",
  "TARGETED_DEVICE_FAMILY" => "1"
}

[app, tests, widget].each do |target|
  target.build_configurations.each do |configuration|
    common_settings.each do |key, expected|
      actual = configuration.build_settings[key]
      assert(actual == expected, "#{target.name} #{configuration.name} #{key}: expected #{expected.inspect}, got #{actual.inspect}")
    end
  end
end

app.build_configurations.each do |configuration|
  settings = configuration.build_settings
  assert(settings["PRODUCT_BUNDLE_IDENTIFIER"] == "com.kamby.CatRobot", "wrong app bundle identifier")
  assert(settings["PRODUCT_MODULE_NAME"] == "CatRobot", "wrong Swift module name")
  assert(settings["GENERATE_INFOPLIST_FILE"] == "NO", "app must use the explicit Info.plist")
  assert(settings["INFOPLIST_FILE"] == "CaRot/Resources/Info.plist", "wrong Info.plist path")
end

tests.build_configurations.each do |configuration|
  settings = configuration.build_settings
  assert(settings["PRODUCT_BUNDLE_IDENTIFIER"] == "com.kamby.CatRobotTests", "wrong test bundle identifier")
  assert(settings["TEST_HOST"] == "$(BUILT_PRODUCTS_DIR)/CatRobot.app/$(BUNDLE_EXECUTABLE_FOLDER_PATH)/CatRobot", "wrong test host")
end

# Every Swift file must be built exactly once by its own target, even after a move.
{ app => "CaRot", tests => "CatRobotTests" }.each do |target, folder|
  sources = target.source_build_phase.files_references.map { |ref| ref.real_path.to_s }.sort
  files = Dir[ROOT.join(folder, "**/*.swift").to_s].sort
  assert(!files.empty? && sources == files, "source membership differs from #{folder}/")
end

# 寝顔と起動コントロール。音声モデル・Hermes・Bluetooth・追加の権限を含めない。
control = app.source_build_phase.files_references.find { |ref| ref.path == "App/OpenCaRotIntent.swift" }
assert(control && widget.source_build_phase.files_references.include?(control), "OpenCaRotIntent must belong to app and widget")
assert(widget.product_type == "com.apple.product-type.app-extension", "CaRotWidgets is not an app extension")
assert(app.dependencies.any? { |dependency| dependency.target == widget }, "CatRobot does not build CaRotWidgets")
embed = app.copy_files_build_phases.find { |phase| phase.files_references.include?(widget.product_reference) }
assert(embed && embed.symbol_dst_subfolder_spec == :plug_ins, "CaRotWidgets must be embedded in the app's PlugIns")
assert(widget.source_build_phase.files_references.map { |reference| reference.real_path.relative_path_from(ROOT).to_s }.sort == %w[
  CaRotWidgets/CaRotWidgets.swift
  CaRot/App/OpenCaRotIntent.swift
  CaRot/Features/Face/FaceExpression.swift
  CaRot/Features/Face/MouthPose.swift
  CaRot/Features/Face/CatFaceAppearance.swift
  CaRot/Features/Face/CatFaceRenderer.swift
  CaRot/Features/Face/CatFaceShapes.swift
  CaRot/Features/Face/CatFaceView.swift
  CaRot/Features/Face/SleepingCatFace.swift
].sort, "CaRotWidgets must compile only the widget, shared control intent and face drawing")
symbols = widget.resources_build_phase.files_references
assert(symbols.size == 1 && symbols.first.real_path == ROOT.join("CaRotWidgets/ControlSymbols.xcassets"),
       "CaRotWidgets must bundle only the control symbol catalog")
assert(app.resources_build_phase.files_references.include?(symbols.first), "control symbol must also resolve in the app")
assert(widget.shell_script_build_phases.empty?, "CaRotWidgets must not run scripts")
assert(widget.package_product_dependencies.empty?, "CaRotWidgets must not link a package")
app_settings = app.build_configurations.to_h { |configuration| [configuration.name, configuration.build_settings] }
widget.build_configurations.each do |configuration|
  settings = configuration.build_settings
  assert(settings["PRODUCT_BUNDLE_IDENTIFIER"] == "com.kamby.CatRobot.Widgets", "wrong widget bundle identifier")
  assert(settings["GENERATE_INFOPLIST_FILE"] == "NO", "the widget must use the explicit Info.plist")
  assert(settings["INFOPLIST_FILE"] == "CaRotWidgets/Info.plist", "wrong widget Info.plist path")
  assert(settings["APPLICATION_EXTENSION_API_ONLY"] == "YES", "the widget must use only extension-safe API")
  assert(settings["SKIP_INSTALL"] == "YES", "the widget must not be archived as its own product")
  assert(!settings.key?("CODE_SIGN_ENTITLEMENTS"), "the widget needs no entitlements")
  %w[MARKETING_VERSION CURRENT_PROJECT_VERSION].each do |key|
    assert(settings[key] && settings[key] == app_settings.fetch(configuration.name)[key], "widget #{key} must match the app")
  end
end
widget_info = Xcodeproj::Plist.read_from_path(ROOT.join("CaRotWidgets/Info.plist").to_s)
assert(widget_info["NSExtension"] == { "NSExtensionPointIdentifier" => "com.apple.widgetkit-extension" }, "wrong widget extension point")
%w[CFBundleShortVersionString CFBundleVersion].each do |key|
  assert(widget_info[key] == info[key], "widget #{key} must follow the app")
end

package_objects = project.objects.select { |object| object.isa == "XCRemoteSwiftPackageReference" }
assert(package_objects.length == 1, "ONNX Runtime must be the only package dependency")
assert(app.package_product_dependencies.map(&:product_name) == ["onnxruntime"], "app must link only ONNX Runtime")
assert(tests.package_product_dependencies.empty?, "tests must not link a package")
assert(project.root_object.package_references.none? { |p| p.repositoryURL.include?("ClaudeForFoundationModels") }, "ClaudeForFoundationModels must be gone")
app.build_configurations.each do |configuration|
  settings = configuration.build_settings
  %w[CODE_SIGN_ENTITLEMENTS CATROBOT_APP_ATTEST_ENVIRONMENT CATROBOT_CLAUDE_CLIENT_ID].each do |key|
    assert(!settings.key?(key), "#{key} must be gone from #{configuration.name}")
  end
  assert(!Array(settings["EXCLUDED_SOURCE_FILE_NAMES"]).include?('"claude-api-key.txt"'), "no Claude key exclusion in #{configuration.name}")
end
assert(app.resources_build_phase.files_references.none? { |r| r&.path.to_s.include?("claude") }, "no Claude resource may be bundled")
assert(project.build_configurations.all? { |c| c.build_settings["ENABLE_USER_SCRIPT_SANDBOXING"] == "YES" }, "script sandboxing must stay on")
%w[GemmaDeviceTests GemmaAppDeviceTests ReplyLatencyDeviceTests].each do |name|
  assert(!PROJECT_PATH.join("xcshareddata/xcschemes/#{name}.xcscheme").file?, "#{name} scheme must be gone")
end

scheme = REXML::Document.new(SCHEME_PATH.read)
testable_names = REXML::XPath.match(scheme, "//TestableReference/BuildableReference").map do |node|
  node.attributes["BlueprintName"]
end
launch_names = REXML::XPath.match(scheme, "//LaunchAction//BuildableReference").map do |node|
  node.attributes["BlueprintName"]
end
assert(testable_names == ["CatRobotTests"], "shared scheme does not test CatRobotTests")
assert(launch_names == ["CatRobot"], "shared scheme does not launch CatRobot")

assert(!APP_PROBE_ROOT.exist?, "app source probe path already exists")
assert(!TEST_PROBE_ROOT.exist?, "test source probe path already exists")

with_probe_sources do
  run_generator!
  probe_project = Xcodeproj::Project.open(PROJECT_PATH.to_s)
  probe_targets = probe_project.targets.to_h { |target| [target.name, target] }
  probe_app = probe_targets.fetch("CatRobot")
  probe_tests = probe_targets.fetch("CatRobotTests")

  assert(
    probe_source_paths(probe_app, APP_PROBE_ROOT) == APP_PROBE_PATHS.map { |path| path.relative_path_from(ROOT.join("CaRot")).to_s }.sort,
    "app source probe paths are not recursively discovered in sorted order"
  )
  assert(
    probe_source_paths(probe_tests, TEST_PROBE_ROOT) == TEST_PROBE_PATHS.map { |path| path.relative_path_from(ROOT.join("CatRobotTests")).to_s }.sort,
    "test source probe paths are not recursively discovered in sorted order"
  )
end

puts "PASS: deterministic CatRobot project contract"

native = app.frameworks_build_phase.files_references.find { |r| r&.path == "LocalAssets/JPreprocess/CJPPronunciation.xcframework" }
assert(native, "native Japanese pronunciation library must be linked")
assert(app.resources_build_phase.files_references.any? { |r| r.path == "LocalAssets/JPreprocess/dictionary" }, "Japanese pronunciation dictionary must be bundled")
assert(app.resources_build_phase.files_references.any? { |r| r.path == "Vendor/JPreprocess" }, "jpreprocess notices must be bundled")
pronunciation_validation = app.shell_script_build_phases.find { |p| p.name == "Validate jpreprocess assets" }
assert(pronunciation_validation && app.build_phases.index(pronunciation_validation) < app.build_phases.index(app.source_build_phase), "jpreprocess must be validated before compilation")
[app, tests].each do |target|
  assert(target.build_configurations.all? { |c| !Array(c.build_settings["SWIFT_INCLUDE_PATHS"]).flat_map { |v| v.split }.include?("$(SRCROOT)/native/japanese-pronunciation/include") }, "native module must come from XCFramework only in #{target.name}")
end
assert(app.copy_files_build_phases.none? { |p| p.files_references.include?(native) }, "static jpreprocess library must not be embedded")

ort = project.root_object.package_references.find { |p| p.repositoryURL.end_with?("onnxruntime-swift-package-manager") }
assert(ort && ort.requirement == { "kind" => "exactVersion", "version" => "1.24.2" }, "pinned ONNX runtime missing")
assert(app.resources_build_phase.files_references.any? { |r| r.path == "LocalAssets/Supertonic" }, "Supertonic bundle missing")
assert(app.shell_script_build_phases.any? { |p| p.name == "Validate Supertonic assets" }, "asset validation missing")
cleanup = app.shell_script_build_phases.find { |p| p.name == "Remove codeless onnxruntime framework" }
assert(cleanup && cleanup.shell_script.include?("onnxruntime.framework"), "codeless framework cleanup missing")
assert(app.build_phases.last.equal?(cleanup), "codeless framework cleanup must be the last build phase")
assert(cleanup.output_paths.empty?,
       "codeless framework cleanup must not collide with the embed or MkDir output")
assert(cleanup.input_paths == ["$(TARGET_BUILD_DIR)/$(FRAMEWORKS_FOLDER_PATH)/onnxruntime.framework/_CodeSignature"],
       "codeless framework cleanup must declare the embedded framework signature as its only input so it runs after the implicit CodeSign")
assert(app.build_configurations.all? { |c| c.build_settings["ENABLE_USER_SCRIPT_SANDBOXING"] == "NO" },
       "the app target must run its script phases unsandboxed so the cleanup can inspect and delete the stub under SYMROOT / DSTROOT")
assert(targets.fetch("CatRobotTests").build_configurations.none? { |c| c.build_settings.key?("ENABLE_USER_SCRIPT_SANDBOXING") },
       "the test target must keep the project-level script sandboxing")

# スタブ除去スクリプトの振る舞い: 記号を公開しないスタブだけを消し、検査や削除の失敗は非 0 で止める。
require "tmpdir"
require "open3"
def run_cleanup(script, products, framework: true, with_binary: nil, mode: nil, signed: false)
  app_dir = File.join(products, "CatRobot.app")
  fw = File.join(app_dir, "Frameworks", "onnxruntime.framework")
  FileUtils.mkdir_p(framework ? fw : File.join(app_dir, "Frameworks"))
  FileUtils.cp(with_binary, File.join(fw, "onnxruntime")) if with_binary
  if signed
    Xcodeproj::Plist.write_to_path({
      "CFBundleIdentifier" => "com.kamby.onnx-signing-fixture",
      "CFBundleExecutable" => "onnxruntime", "CFBundlePackageType" => "FMWK",
      "CFBundleVersion" => "1"
    }, File.join(fw, "Info.plist"))
    signing, status = Open3.capture2e("/usr/bin/codesign", "--force", "--sign", "-", fw)
    assert(status.success?, "fixture framework signing failed: #{signing}")
  end
  File.chmod(mode, File.join(app_dir, "Frameworks")) if mode
  out, status = Open3.capture2e({ "TARGET_BUILD_DIR" => products, "FRAMEWORKS_FOLDER_PATH" => "CatRobot.app/Frameworks" }, "/bin/sh", "-c", script)
  [out, status.exitstatus, File.exist?(fw)]
ensure
  File.chmod(0o755, File.join(app_dir, "Frameworks")) if mode && File.directory?(File.join(app_dir, "Frameworks"))
end

Dir.mktmpdir("cat-onnx-cleanup") do |dir|
  stub = File.join(dir, "stub.dylib")
  real = File.join(dir, "real.dylib")
  src = File.join(dir, "real.c")
  File.write(src, "int OrtGetApiBase(void) { return 0; }\n")
  system("xcrun", "clang", "-dynamiclib", "-x", "c", "/dev/null", "-o", stub, exception: true)
  system("xcrun", "clang", "-dynamiclib", src, "-o", real, exception: true)
  script = cleanup.shell_script

  out, code, remains = run_cleanup(script, File.join(dir, "stub"), with_binary: stub)
  assert(code == 0 && !remains && out.include?("Removed codeless"), "stub must be removed: #{out}")

  out, code, remains = run_cleanup(script, File.join(dir, "real"), with_binary: real)
  assert(code == 0 && remains && out.include?("not a codeless stub"), "a real dylib must be kept: #{out}")

  out, code, remains = run_cleanup(script, File.join(dir, "signed-stub"), with_binary: stub, signed: true)
  assert(code == 0 && !remains, "a signed codeless stub must still be removed: #{out}")

  real_products = File.join(dir, "signed-real")
  out, code, remains = run_cleanup(script, real_products, with_binary: real, signed: true)
  assert(code == 0 && remains, "a signed real dylib must be kept: #{out}")
  verification, status = Open3.capture2e("/usr/bin/codesign", "--verify", "--strict",
    File.join(real_products, "CatRobot.app/Frameworks/onnxruntime.framework"))
  assert(status.success?, "cleanup must preserve the real dylib signature: #{verification}")

  out, code, remains = run_cleanup(script, File.join(dir, "absent"), framework: false)
  assert(code == 0 && !remains && out.include?("nothing to remove"), "missing framework must be a no-op: #{out}")

  unreadable = File.join(dir, "unreadable")
  FileUtils.mkdir_p(File.join(unreadable, "CatRobot.app", "Frameworks", "onnxruntime.framework"))
  FileUtils.cp(stub, File.join(unreadable, "CatRobot.app", "Frameworks", "onnxruntime.framework", "onnxruntime"))
  File.chmod(0o000, File.join(unreadable, "CatRobot.app", "Frameworks", "onnxruntime.framework", "onnxruntime"))
  out, code, remains = run_cleanup(script, unreadable)
  assert(code == 1 && remains && out.include?("could not inspect"), "unreadable binary must fail loudly: #{out}")

  out, code, remains = run_cleanup(script, File.join(dir, "locked"), with_binary: stub, mode: 0o555)
  assert(code == 1 && remains && out.include?("could not remove"), "removal failure must fail loudly: #{out}")
end

{
  "SupertonicIntegrationDeviceTests" => ["SUPER_INTEGRATION_TESTS"],
  "AudioSessionDeviceTests" => ["SUPER_INTEGRATION_TESTS", "CAROT_AUDIO_TEST"]
}.each do |name, environment_keys|
  path = PROJECT_PATH.join("xcshareddata/xcschemes/#{name}.xcscheme")
  assert(path.file?, "#{name} scheme missing")
  document = REXML::Document.new(path.read)
  action = REXML::XPath.first(document, "//TestAction")
  environment = REXML::XPath.match(action, "EnvironmentVariables/EnvironmentVariable").select do |variable|
    variable.attributes["value"] == "1" && variable.attributes["isEnabled"] == "YES"
  end
  selected = REXML::XPath.match(action, "Testables/TestableReference[@useTestSelectionWhitelist='YES']/SelectedTests/Test")
  assert(action.attributes["buildConfiguration"] == "Debug", "#{name} must test the Debug build")
  assert(action.attributes["shouldUseLaunchSchemeArgsEnv"] == "NO", "#{name} must use its own environment")
  assert(environment.map { |variable| variable.attributes["key"] } == environment_keys, "#{name} environment mismatch")
  assert(selected.map { |test| test.attributes["Identifier"] } == [name], "#{name} must run only its own tests")
end
