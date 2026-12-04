#!/usr/bin/env python3
from pathlib import Path
import json
import re
import sys
from pbxproj import XcodeProject

HERE=Path(__file__).resolve().parent
PROJECT=HERE/"MCPEWatch.xcodeproj/project.pbxproj"
errors=[]
checks={}

def require(condition,message):
    if not condition: errors.append(message)

project=XcodeProject.load(str(PROJECT))
target=project.get_target_by_name("MCPEWatch")
require(target is not None,"MCPEWatch target is missing")
parents={}
for oid in project.objects.get_keys():
    obj=project.objects[oid]
    for child in getattr(obj,"children",[]): parents[str(child)]=oid
root=project.objects[project.rootObject]
def full_path(ref):
    parts=[str(getattr(ref,"path",getattr(ref,"name","")))]
    current=str(ref.get_id());root_id=str(root.mainGroup)
    while current in parents:
        current=parents[current];obj=project.objects[current]
        if current==root_id: break
        value=str(getattr(obj,"path",""))
        if value: parts.append(value)
    return "/".join(reversed(parts))

source_names=[];resource_names=[];frameworks=[];missing=[]
for phase_id in target.buildPhases:
    phase=project.objects[phase_id]
    for build_id in getattr(phase,"files",[]):
        build=project.objects[build_id];ref=project.objects[build.fileRef]
        path=str(getattr(ref,"path",getattr(ref,"name","")))
        if phase.isa=="PBXFrameworksBuildPhase":
            frameworks.append(Path(path).name);continue
        if phase.isa not in ("PBXSourcesBuildPhase","PBXResourcesBuildPhase"):continue
        if ref.isa=="PBXFileReference":
            absolute=(HERE/full_path(ref)).resolve()
            if not absolute.exists():missing.append(str(absolute))
        if phase.isa=="PBXSourcesBuildPhase":source_names.append(Path(path).name)
        else:resource_names.append(Path(path).name)

required_sources={"WatchGLSpriteKit.mm","WatchGLShaders.metal","WatchEngineBridge.mm","AppPlatform_watchOS.mm","WatchOpenAL.mm","MinecraftPEWatchApp.swift","WatchGameController.swift","WatchGameView.swift","NinecraftApp.cpp","SoundEngine.mm","SoundSystemAL.cpp"}
for name in sorted(required_sources):require(source_names.count(name)==1,f"Expected one compiled {name}, got {source_names.count(name)}")
for name in ("foliagecolor.png","grasscolor.png","sun.png","moon.png"):
    require(resource_names.count(name)==1,f"Required game resource is missing: {name}")
for name in ("main.mm","minecraftpeAppDelegate.mm","EAGLView.m","AppPlatform_iOS.mm","WatchGameScene.swift","WatchGLRenderer.mm","WatchGLSoftware.cpp","WatchGLMetal.mm"):
    require(name not in source_names,f"Obsolete source is still compiled: {name}")
for name in source_names:
    require(not name.startswith("IASK"),f"Legacy iOS settings source is still compiled: {name}")
for name in ("Metal.framework","OpenGLES.framework","OpenAL.framework","UIKit.framework","AudioToolbox.framework"):
    require(name not in frameworks,f"Unsupported framework is linked: {name}")
for name in ("WatchKit.framework","AVFoundation.framework","Foundation.framework","CoreGraphics.framework","ImageIO.framework","SpriteKit.framework","SceneKit.framework"):
    require(name in frameworks,f"Required framework is missing: {name}")
require(not missing,"Missing source/resource paths: "+str(missing))
require(len(resource_names)>=150,f"Too few bundled game resources: {len(resource_names)}")
checks["compiled_sources"]=len(source_names);checks["bundled_resources"]=len(resource_names);checks["frameworks"]=frameworks;checks["missing_paths"]=missing

config_list=project.objects[target.buildConfigurationList]
for config_id in config_list.buildConfigurations:
    config=project.objects[config_id];settings=config.buildSettings
    require(str(settings.get("SDKROOT",None))=="watchos",f"{config.name}: SDKROOT is not watchos")
    require(str(settings.get("WATCHOS_DEPLOYMENT_TARGET",None))=="10.0",f"{config.name}: wrong deployment target")
    definitions=str(settings.get("GCC_PREPROCESSOR_DEFINITIONS",""))
    require("PLATFORM_WATCHOS=1" in definitions,f"{config.name}: PLATFORM_WATCHOS is missing")
    for disabled in ("NO_NETWORK","NO_SOUND","DEMO_MODE"):
        require(disabled not in definitions,f"{config.name}: full feature disabled by {disabled}")
    require(str(settings.get("PRODUCT_BUNDLE_IDENTIFIER",None))=="com.mcpe.watch061.watchkitapp",f"{config.name}: Watch bundle identifier is not the iPhone host child")
    require(str(settings.get("INFOPLIST_KEY_WKCompanionAppBundleIdentifier",None))=="com.mcpe.watch061",f"{config.name}: companion bundle identifier is missing")

companion=project.get_target_by_name("MCPECompanion")
require(companion is not None,"MCPECompanion target is missing")
if companion is not None:
    companion_sources=[];embedded_watch=False
    for phase_id in companion.buildPhases:
        phase=project.objects[phase_id]
        if phase.isa=="PBXSourcesBuildPhase":
            for build_id in phase.files:
                ref=project.objects[project.objects[build_id].fileRef]
                companion_sources.append(Path(str(getattr(ref,"path",""))).name)
        if phase.isa=="PBXCopyFilesBuildPhase":
            require(str(getattr(phase,"dstPath",""))=="$(CONTENTS_FOLDER_PATH)/Watch","Watch embed destination is not Contents/Watch")
            require(str(getattr(phase,"dstSubfolderSpec",""))=="16","Watch embed phase must use the products directory")
            for build_id in getattr(phase,"files",[]):
                if str(project.objects[build_id].fileRef)==str(target.productReference):embedded_watch=True
    require(companion_sources==["CompanionApp.swift"],f"Companion must compile only its empty SwiftUI host, got {companion_sources}")
    require(embedded_watch,"MCPEWatch.app is not embedded in the iPhone companion")
    dependency_targets=[str(project.objects[x].target) for x in companion.dependencies]
    require(str(target.get_id()) in dependency_targets,"Companion has no target dependency on MCPEWatch")
    companion_config_list=project.objects[companion.buildConfigurationList]
    for config_id in companion_config_list.buildConfigurations:
        settings=project.objects[config_id].buildSettings
        require(str(settings.get("SDKROOT",None))=="iphoneos",f"Companion {config_id}: SDKROOT is not iphoneos")
        require(str(settings.get("PRODUCT_BUNDLE_IDENTIFIER",None))=="com.mcpe.watch061",f"Companion {config_id}: wrong bundle identifier")
    checks["companion_sources"]=companion_sources;checks["embedded_watch_app"]=embedded_watch;checks["companion_bundle_id"]="com.mcpe.watch061"

header=(HERE/"MinecraftPEWatch/Renderer/GLES/gl.h").read_text(encoding="utf-8")
renderer=(HERE/"MinecraftPEWatch/Renderer/WatchGLSpriteKit.mm").read_text(encoding="utf-8")
prototypes=set(re.findall(r"^(?:void|GLuint|GLenum|const\s+GLubyte\s*\*)\s*(gl[A-Z]\w*)\s*\(",header,re.M))
definitions=set(re.findall(r"(?:^|[};])\s*(?:void|GLuint|GLenum|const\s+GLubyte\s*\*)\s*(gl[A-Z]\w*)\s*\(",renderer))
missing_gl=sorted(prototypes-definitions)
require(not missing_gl,"Missing GL implementations: "+str(missing_gl))
checks["gl_prototypes"]=len(prototypes);checks["gl_implementations"]=len(definitions);checks["missing_gl"]=missing_gl

checks["status"]="PASS" if not errors else "FAIL"
checks["errors"]=errors
report=HERE/"validation_report.json"
report.write_text(json.dumps(checks,ensure_ascii=False,indent=2),encoding="utf-8")
print(json.dumps(checks,ensure_ascii=False,indent=2))
sys.exit(1 if errors else 0)
