#!/usr/bin/env python3
"""Reproducibly derives the watchOS project from the upstream iOS project.
Run from any directory: python generate_watchos_project.py
Requires: python -m pip install pbxproj
"""
from pathlib import Path
import json
import os
import shutil
import struct
import zlib
from pbxproj import XcodeProject, PBXGenericObject
from pbxproj.PBXKey import PBXKey
from pbxproj.pbxextensions.ProjectFiles import ProjectFiles, FileOptions
ProjectFiles._FILE_TYPES[".metal"] = ("sourcecode.metal", "PBXSourcesBuildPhase")

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
SOURCE_PROJECT = ROOT / "project/iosproj/minecraftpe.xcodeproj/project.pbxproj"
OUTPUT_PROJECT = HERE / "MCPEWatch.xcodeproj"
TARGET = "MCPEWatch"
COMPANION = "MCPECompanion"
COMPANION_BUNDLE_ID = "com.mcpe.watch061"

def remove_from_phase(project, phase, build_file_id):
    phase.files = [x for x in phase.files if x != build_file_id]

def write_png(path: Path, size=1024):
    def inside(px, py, polygon):
        hit = False
        j = len(polygon) - 1
        for i in range(len(polygon)):
            xi, yi = polygon[i]; xj, yj = polygon[j]
            if ((yi > py) != (yj > py)) and px < (xj-xi)*(py-yi)/(yj-yi)+xi:
                hit = not hit
            j = i
        return hit
    top = [(512,130),(820,305),(512,480),(204,305)]
    left = [(204,305),(512,480),(512,840),(204,665)]
    right = [(512,480),(820,305),(820,665),(512,840)]
    rows = []
    for y in range(size):
        row = bytearray([0])
        for x in range(size):
            color = (20 + 18*y//size, 27 + 24*y//size, 38 + 30*y//size, 255)
            if inside(x,y,left): color = (126,78,42,255)
            if inside(x,y,right): color = (98,57,31,255)
            if inside(x,y,top): color = (91,174,67,255)
            if inside(x,y,top) and ((x//64+y//64)%5==0): color = (111,193,75,255)
            if (inside(x,y,left) or inside(x,y,right)) and 470 < y < 545:
                color = (80,150,54,255)
            if (x-390)**2+(y-180)**2 < 45**2: color=(244,211,93,255)
            row.extend(color)
        rows.append(bytes(row))
    raw = b"".join(rows)
    def chunk(kind, data):
        return struct.pack(">I",len(data))+kind+data+struct.pack(">I",zlib.crc32(kind+data)&0xffffffff)
    png = b"\x89PNG\r\n\x1a\n"+chunk(b"IHDR",struct.pack(">IIBBBBB",size,size,8,6,0,0,0))+chunk(b"IDAT",zlib.compress(raw,9))+chunk(b"IEND",b"")
    path.write_bytes(png)

def make_assets():
    root = HERE / "MinecraftPEWatch/Assets.xcassets"
    icons = root / "AppIcon.appiconset"
    icons.mkdir(parents=True, exist_ok=True)
    (root / "Contents.json").write_text(json.dumps({"info":{"author":"xcode","version":1}}),encoding="utf-8")
    write_png(icons / "AppIcon.png")
    contents = {"images":[{"filename":"AppIcon.png","idiom":"universal","platform":"watchos","size":"1024x1024"}],"info":{"author":"xcode","version":1}}
    (icons / "Contents.json").write_text(json.dumps(contents,indent=2),encoding="utf-8")

def write_scheme(target_id, target_name=TARGET):
    schemes = OUTPUT_PROJECT / "xcshareddata/xcschemes"
    schemes.mkdir(parents=True, exist_ok=True)
    app_name = f"{target_name}.app"
    scheme = f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="1600" version="1.7">
  <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">
    <BuildActionEntries><BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">
      <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{target_id}" BuildableName="{app_name}" BlueprintName="{target_name}" ReferencedContainer="container:MCPEWatch.xcodeproj"/>
    </BuildActionEntry></BuildActionEntries>
  </BuildAction>
  <TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv="YES"/>
  <LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" debugServiceExtension="internal" allowLocationSimulation="YES">
    <BuildableProductRunnable runnableDebuggingMode="0"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{target_id}" BuildableName="{app_name}" BlueprintName="{target_name}" ReferencedContainer="container:MCPEWatch.xcodeproj"/></BuildableProductRunnable>
  </LaunchAction>
  <ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES">
    <BuildableProductRunnable runnableDebuggingMode="0"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{target_id}" BuildableName="{app_name}" BlueprintName="{target_name}" ReferencedContainer="container:MCPEWatch.xcodeproj"/></BuildableProductRunnable>
  </ProfileAction>
  <AnalyzeAction buildConfiguration="Debug"/><ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>'''
    (schemes / f"{target_name}.xcscheme").write_text(scheme,encoding="utf-8")

def make_companion_assets():
    root = HERE / "Companion/Assets.xcassets"
    icons = root / "AppIcon.appiconset"
    icons.mkdir(parents=True, exist_ok=True)
    (root / "Contents.json").write_text(json.dumps({"info":{"author":"xcode","version":1}}),encoding="utf-8")
    shutil.copy2(HERE / "MinecraftPEWatch/Assets.xcassets/AppIcon.appiconset/AppIcon.png", icons / "AppIcon.png")
    contents = {"images":[{"filename":"AppIcon.png","idiom":"universal","platform":"ios","size":"1024x1024"}],"info":{"author":"xcode","version":1}}
    (icons / "Contents.json").write_text(json.dumps(contents,indent=2),encoding="utf-8")

def add_object(project, isa, **values):
    object_id = PBXGenericObject._generate_id()
    obj = project.objects._get_instance(isa, {"isa": isa, **values})
    obj["_id"] = PBXKey(object_id, obj)
    project.objects[object_id] = obj
    return obj

def add_companion(project, watch_target):
    product = add_object(project, "PBXFileReference", explicitFileType="wrapper.application", includeInIndex="0", path=f"{COMPANION}.app", sourceTree="BUILT_PRODUCTS_DIR")
    for group in project.objects.get_objects_in_section("PBXGroup"):
        if str(getattr(group, "path", getattr(group, "name", ""))) == "Products":
            group.children.append(product.get_id())
            break
    sources = add_object(project, "PBXSourcesBuildPhase", buildActionMask="2147483647", files=[], runOnlyForDeploymentPostprocessing="0")
    frameworks = add_object(project, "PBXFrameworksBuildPhase", buildActionMask="2147483647", files=[], runOnlyForDeploymentPostprocessing="0")
    resources = add_object(project, "PBXResourcesBuildPhase", buildActionMask="2147483647", files=[], runOnlyForDeploymentPostprocessing="0")
    watch_build_file = add_object(project, "PBXBuildFile", fileRef=watch_target.productReference, settings={"ATTRIBUTES":["RemoveHeadersOnCopy"]})
    embed_watch = add_object(project, "PBXCopyFilesBuildPhase", buildActionMask="2147483647", dstPath="$(CONTENTS_FOLDER_PATH)/Watch", dstSubfolderSpec="16", files=[watch_build_file.get_id()], name="Embed Watch Content", runOnlyForDeploymentPostprocessing="0")
    dependency = add_object(project, "PBXTargetDependency", target=watch_target.get_id(), name=TARGET)
    configuration_ids = []
    for name in ("Debug", "Release"):
        configuration = add_object(project, "XCBuildConfiguration", name=name, buildSettings={
            "SDKROOT":"iphoneos",
            "SUPPORTED_PLATFORMS":"iphoneos iphonesimulator",
            "IPHONEOS_DEPLOYMENT_TARGET":"17.0",
            "TARGETED_DEVICE_FAMILY":"1",
            "PRODUCT_NAME":COMPANION,
            "PRODUCT_BUNDLE_IDENTIFIER":COMPANION_BUNDLE_ID,
            "CODE_SIGN_STYLE":"Automatic",
            "INFOPLIST_FILE":"Companion/Info.plist",
            "GENERATE_INFOPLIST_FILE":"NO",
            "ASSETCATALOG_COMPILER_APPICON_NAME":"AppIcon",
            "SWIFT_VERSION":"5.9",
            "CLANG_ENABLE_MODULES":"YES",
            "ENABLE_BITCODE":"NO",
            "SKIP_INSTALL":"NO",
            "ALWAYS_EMBED_SWIFT_STANDARD_LIBRARIES":"YES",
            "LD_RUNPATH_SEARCH_PATHS":"$(inherited) @executable_path/Frameworks",
        })
        configuration_ids.append(configuration.get_id())
    configuration_list = add_object(project, "XCConfigurationList", buildConfigurations=configuration_ids, defaultConfigurationIsVisible="0", defaultConfigurationName="Release")
    target = add_object(project, "PBXNativeTarget", buildConfigurationList=configuration_list.get_id(), buildPhases=[sources.get_id(),frameworks.get_id(),resources.get_id(),embed_watch.get_id()], buildRules=[], dependencies=[dependency.get_id()], name=COMPANION, productName=COMPANION, productReference=product.get_id(), productType="com.apple.product-type.application")
    project.objects[project.rootObject].targets.append(target.get_id())
    project.add_file("Companion/CompanionApp.swift",target_name=COMPANION,force=True)
    project.add_file("Companion/Assets.xcassets",target_name=COMPANION,force=True)
    return target

def main():
    if not SOURCE_PROJECT.exists(): raise SystemExit(f"Missing {SOURCE_PROJECT}")
    if OUTPUT_PROJECT.exists(): shutil.rmtree(OUTPUT_PROJECT)
    OUTPUT_PROJECT.mkdir(parents=True)
    shutil.copy2(SOURCE_PROJECT, OUTPUT_PROJECT / "project.pbxproj")
    project = XcodeProject.load(str(OUTPUT_PROJECT / "project.pbxproj"))
    target = project.get_target_by_name("minecraftpe")
    target.name = TARGET
    target.productName = TARGET
    product = project.objects[target.productReference]
    product.name = "MCPEWatch.app"
    product.path = "MCPEWatch.app"
    project_root = project.objects[project.rootObject]
    project_root.targets = [target.get_id()]
    if hasattr(project_root,"attributes") and "TargetAttributes" in project_root.attributes:
        del project_root.attributes["TargetAttributes"]

    obsolete_sources = {"main.mm","minecraftpeAppDelegate.mm","minecraftpeViewController.mm","EAGLView.m","MouseHandler.mm","ShowKeyboardView.mm","AppPlatform_iOS.mm","FileUtil.cpp","CreateNewWorldViewController.mm","RenameMPWorldViewController.mm","BaseDialogController.mm","PVRTexture.m"}
    for phase_id in list(target.buildPhases):
        phase = project.objects[phase_id]
        if phase.isa == "PBXSourcesBuildPhase":
            for build_id in list(phase.files):
                build = project.objects[build_id]
                ref = project.objects[build.fileRef]
                source_path = str(getattr(ref,"path",""))
                source_name = Path(source_path).name
                if "InAppSettingsKit" in source_path or source_name.startswith("IASK") or source_name in obsolete_sources or Path(source_path).suffix in {".h",".hpp"}:
                    remove_from_phase(project,phase,build_id)
        elif phase.isa == "PBXResourcesBuildPhase":
            for build_id in list(phase.files):
                build = project.objects[build_id]
                ref = project.objects[build.fileRef]
                path = str(getattr(ref,"path",getattr(ref,"name","")))
                name = Path(path).name
                if path.endswith((".xib",".storyboard",".bundle")) or name in {"InfoPlist.strings","CMakeLists.txt"} or name.startswith(("Default","Icon")):
                    remove_from_phase(project,phase,build_id)
        elif phase.isa == "PBXFrameworksBuildPhase":
            for build_id in list(phase.files):
                build = project.objects[build_id]
                ref = project.objects[build.fileRef]
                path = str(getattr(ref,"path",""))
                if any(x in path for x in ("OpenAL.framework","OpenGLES.framework","UIKit.framework","QuartzCore.framework","AudioToolbox.framework")):
                    remove_from_phase(project,phase,build_id)

    os.chdir(HERE)
    for relative in [
        "System/Library/Frameworks/WatchKit.framework",
        "System/Library/Frameworks/ImageIO.framework",
        "System/Library/Frameworks/SpriteKit.framework",
        "System/Library/Frameworks/SceneKit.framework",
    ]:
        project.add_file(relative,tree="SDKROOT",target_name=TARGET,force=True,file_options=FileOptions(embed_framework=False,code_sign_on_copy=False))
    for path in sorted((HERE / "MinecraftPEWatch").rglob("*")):
        if path.is_file() and path.name in {"WatchGLSoftware.cpp", "WatchGLMetal.mm", "WatchGLShaders.metal"}:
            continue  # Reference, direct-Metal experiment and the retired SCNProgram shader; none is linked into watchOS.
        if path.is_file() and path.suffix in {".swift",".mm",".cpp",".h",".metal"}:
            relative_path = path.relative_to(HERE).as_posix()
            project.add_file(relative_path,target_name=TARGET,force=True)
    project.add_file("MinecraftPEWatch/Assets.xcassets",target_name=TARGET,force=True)
    for resource in ("foliagecolor.png", "grasscolor.png"):
        project.add_file(f"../../data/images/misc/{resource}",target_name=TARGET,force=True)
    for resource in ("sun.png", "moon.png"):
        project.add_file(f"../../data/images/terrain/{resource}",target_name=TARGET,force=True)
    for directory, resources in (
        ("misc", ("shadow.png", "vignette.png", "water.png")),
        ("gui", ("cursor.png", "gui2.png", "pi_title.png")),
        ("gui/logo", ("github.png", "raknet_high_72.png")),
    ):
        for resource in resources:
            project.add_file(f"../../data/images/{directory}/{resource}",target_name=TARGET,force=True)

    config_list = project.objects[target.buildConfigurationList]
    configs = [project.objects[x] for x in config_list.buildConfigurations]
    for config in configs:
        settings = config.buildSettings
        for key in ["IPHONEOS_DEPLOYMENT_TARGET","INFOPLIST_FILE","VALID_ARCHS","ARCHS","GCC_PREFIX_HEADER","GCC_PRECOMPILE_PREFIX_HEADER","DEVELOPMENT_TEAM"]:
            if key in settings: del settings[key]
        watch_settings = {
            "SDKROOT":"watchos",
            "SUPPORTED_PLATFORMS":"watchos watchsimulator",
            "WATCHOS_DEPLOYMENT_TARGET":"10.0",
            "TARGETED_DEVICE_FAMILY":"4",
            "PRODUCT_NAME":"MCPEWatch",
            "PRODUCT_BUNDLE_IDENTIFIER":"com.mcpe.watch061.watchkitapp",
            "CODE_SIGN_STYLE":"Automatic",
            "CLANG_ENABLE_OBJC_ARC":"YES",
            "CLANG_ENABLE_MODULES":"YES",
            "CLANG_CXX_LANGUAGE_STANDARD":"gnu++14",
            "CLANG_CXX_LIBRARY":"libc++",
            "GCC_C_LANGUAGE_STANDARD":"gnu11",
            "SWIFT_VERSION":"5.9",
            "SWIFT_OBJC_BRIDGING_HEADER":"MinecraftPEWatch/WatchEngineBridge.h",
            "GENERATE_INFOPLIST_FILE":"YES",
            "INFOPLIST_KEY_CFBundleDisplayName":"MCPE Watch",
            "INFOPLIST_KEY_WKApplication":"YES",
            "INFOPLIST_KEY_WKCompanionAppBundleIdentifier":COMPANION_BUNDLE_ID,
            "INFOPLIST_KEY_LSApplicationCategoryType":"public.app-category.games",
            "INFOPLIST_KEY_NSLocalNetworkUsageDescription":"MCPE 0.6.1 局域网联机",
            "ASSETCATALOG_COMPILER_APPICON_NAME":"AppIcon",
            "ENABLE_BITCODE":"NO",
            "SKIP_INSTALL":"NO",
            "LD_RUNPATH_SEARCH_PATHS":"$(inherited) @executable_path/Frameworks",
            "GCC_PREPROCESSOR_DEFINITIONS":"$(inherited) PLATFORM_WATCHOS=1",
            "HEADER_SEARCH_PATHS":"$(inherited) $(SRCROOT)/../../src $(SRCROOT)/../../src/raknet $(SRCROOT)/MinecraftPEWatch/Renderer $(SRCROOT)/MinecraftPEWatch/Audio",
            "OTHER_LDFLAGS":"$(inherited) -lc++",
        }
        for key, value in watch_settings.items():
            settings[key] = value
    companion = add_companion(project, target)
    project.save()
    write_scheme(target.get_id())
    write_scheme(companion.get_id(), COMPANION)
    print(f"Generated {OUTPUT_PROJECT} with watchOS and iPhone companion targets")

if __name__ == "__main__":
    make_assets()
    make_companion_assets()
    main()
