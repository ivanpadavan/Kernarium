# SPDX-License-Identifier: GPL-2.0-or-later

if(NOT UML_APPLE_PLATFORM MATCHES "^ios")
    message(FATAL_ERROR "The NativeScript host requires an iOS SDK")
endif()
set(UML_IOS_BRIDGE_DEPENDENCY_PREFIX
    "${PROJECT_SOURCE_DIR}/.build/dependencies/ios-bridge/${UML_APPLE_PLATFORM}-arm64"
    CACHE PATH "Verified static NativeScript and Cap'n Proto prefix")
set(_bridge_builder "${PROJECT_SOURCE_DIR}/dependencies/build-ios-bridge.py")
set(_metadata_builder "${PROJECT_SOURCE_DIR}/dependencies/build-ios-bridge-metadata.py")
set(UML_IOS_BRIDGE_METADATA_PREFIX
    "${PROJECT_SOURCE_DIR}/.build/dependencies/ios-bridge-metadata/macos-arm64"
    CACHE PATH "Verified NativeScript metadata generator")
execute_process(COMMAND "${Python3_EXECUTABLE}" "${_metadata_builder}"
    --prefix "${UML_IOS_BRIDGE_METADATA_PREFIX}" --verify-only
    COMMAND_ERROR_IS_FATAL ANY)
set(UML_IOS_BRIDGE_TOOLS_PREFIX
    "${PROJECT_SOURCE_DIR}/.build/dependencies/ios-bridge/macos-arm64"
    CACHE PATH "Verified native Cap'n Proto schema compiler")
execute_process(COMMAND "${Python3_EXECUTABLE}" "${_bridge_builder}"
    --platform "${UML_APPLE_PLATFORM}" --prefix "${UML_IOS_BRIDGE_DEPENDENCY_PREFIX}" --verify-only
    COMMAND_ERROR_IS_FATAL ANY)
execute_process(COMMAND "${Python3_EXECUTABLE}" "${_bridge_builder}"
    --platform macos --prefix "${UML_IOS_BRIDGE_TOOLS_PREFIX}" --verify-only
    COMMAND_ERROR_IS_FATAL ANY)
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS
    "${_metadata_builder}" "${PROJECT_SOURCE_DIR}/dependencies/ios-bridge/metadata-archives.tsv"
    "${UML_IOS_BRIDGE_METADATA_PREFIX}/share/ios-bridge/receipt.json"
    "${_bridge_builder}" "${PROJECT_SOURCE_DIR}/dependencies/manifest.tsv"
    "${PROJECT_SOURCE_DIR}/dependencies/ios-bridge/archives.tsv"
    "${UML_IOS_BRIDGE_TOOLS_PREFIX}/share/ios-bridge/receipt.json"
    "${UML_IOS_BRIDGE_DEPENDENCY_PREFIX}/share/ios-bridge/receipt.json")
add_custom_target(ios-bridge-dependencies-verify
    COMMAND "${Python3_EXECUTABLE}" "${_metadata_builder}"
        --prefix "${UML_IOS_BRIDGE_METADATA_PREFIX}" --verify-only
    COMMAND "${Python3_EXECUTABLE}" "${_bridge_builder}"
        --platform "${UML_APPLE_PLATFORM}" --prefix "${UML_IOS_BRIDGE_DEPENDENCY_PREFIX}" --verify-only
    COMMAND "${Python3_EXECUTABLE}" "${_bridge_builder}"
        --platform macos --prefix "${UML_IOS_BRIDGE_TOOLS_PREFIX}" --verify-only
    VERBATIM)

if(UML_APPLE_PLATFORM STREQUAL "ios-simulator")
    set(_metadata_sdk iphonesimulator)
else()
    set(_metadata_sdk iphoneos)
endif()
set(UML_IOS_BRIDGE_METADATA_BINARY "${CMAKE_CURRENT_BINARY_DIR}/metadata-arm64.bin" PARENT_SCOPE)
set(_metadata_binary "${CMAKE_CURRENT_BINARY_DIR}/metadata-arm64.bin")
execute_process(COMMAND xcrun --sdk "${_metadata_sdk}" --show-sdk-path
    OUTPUT_VARIABLE _metadata_sdk_path OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
add_custom_command(OUTPUT "${_metadata_binary}"
    COMMAND "${Python3_EXECUTABLE}" "${CMAKE_CURRENT_SOURCE_DIR}/generate-metadata.py"
        --generator-prefix "${UML_IOS_BRIDGE_METADATA_PREFIX}" --sdk "${_metadata_sdk}"
        --output "${_metadata_binary}"
    DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/generate-metadata.py" "${CMAKE_CURRENT_SOURCE_DIR}/metadata.h"
        "${UML_IOS_BRIDGE_METADATA_PREFIX}/share/ios-bridge/receipt.json"
        "${_metadata_sdk_path}/SDKSettings.json"
    VERBATIM)
add_custom_target(ios-bridge-sdk-metadata DEPENDS "${_metadata_binary}")
add_dependencies(ios-bridge-sdk-metadata ios-bridge-dependencies-verify)

set(_bridge_schema "${PROJECT_SOURCE_DIR}/tools/ios-bridge/schema/bridge.capnp")
add_custom_command(OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/bridge.capnp.c++"
        "${CMAKE_CURRENT_BINARY_DIR}/bridge.capnp.h"
    COMMAND "${UML_IOS_BRIDGE_TOOLS_PREFIX}/bin/capnp" compile
        "-o${UML_IOS_BRIDGE_TOOLS_PREFIX}/bin/capnpc-c++:${CMAKE_CURRENT_BINARY_DIR}"
        "-I${UML_IOS_BRIDGE_TOOLS_PREFIX}/include"
        "--src-prefix=${PROJECT_SOURCE_DIR}/tools/ios-bridge/schema" "${_bridge_schema}"
    DEPENDS "${_bridge_schema}" "${UML_IOS_BRIDGE_TOOLS_PREFIX}/share/ios-bridge/receipt.json"
    VERBATIM)
add_library(KernariumNativeScriptHost STATIC NativeScriptHost.h NativeScriptHost.mm
    BridgeConnection.h BridgeConnection.mm "${CMAKE_CURRENT_BINARY_DIR}/bridge.capnp.c++")
uml_declare_architecture_target(KernariumNativeScriptHost app)
add_dependencies(KernariumNativeScriptHost ios-bridge-dependencies-verify)
add_dependencies(KernariumNativeScriptHost ios-bridge-sdk-metadata)
target_include_directories(KernariumNativeScriptHost PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}")
target_include_directories(KernariumNativeScriptHost SYSTEM PRIVATE
    "${UML_IOS_BRIDGE_DEPENDENCY_PREFIX}/include")
target_include_directories(KernariumNativeScriptHost PRIVATE "${CMAKE_CURRENT_BINARY_DIR}")
target_compile_options(KernariumNativeScriptHost PRIVATE
    "-fmacro-prefix-map=${PROJECT_SOURCE_DIR}=."
    "-fmacro-prefix-map=${UML_IOS_BRIDGE_DEPENDENCY_PREFIX}/include=ios-bridge/include")
target_link_options(KernariumNativeScriptHost INTERFACE -ObjC)
set(_bridge_system_frameworks
    "-framework Foundation" "-framework UIKit" "-framework CoreFoundation"
    "-framework QuartzCore" "-framework MobileCoreServices" "-framework EventKit")
target_link_libraries(KernariumNativeScriptHost PUBLIC ${_bridge_system_frameworks})
set(_bridge_archives)
foreach(_library NativeScript ffi zip v8_libbase v8_libplatform v8_base_without_compiler
        v8_compiler v8_bigint v8_snapshot v8_third_party cppgc_base
        torque_generated_initializers torque_generated_definitions v8_heap_base
        crdtp crdtp_platform inspector inspector_string_conversions)
    set(_archive "${UML_IOS_BRIDGE_DEPENDENCY_PREFIX}/lib/lib${_library}.a")
    if(NOT EXISTS "${_archive}")
        message(FATAL_ERROR "Bridge dependency prefix is missing ${_library}")
    endif()
    target_link_libraries(KernariumNativeScriptHost PUBLIC "${_archive}")
    list(APPEND _bridge_archives "${_archive}")
endforeach()
foreach(_library capnp-rpc capnp kj-async kj)
    set(_archive "${UML_IOS_BRIDGE_DEPENDENCY_PREFIX}/lib/lib${_library}.a")
    target_link_libraries(KernariumNativeScriptHost PUBLIC "${_archive}")
    list(APPEND _bridge_archives "${_archive}")
endforeach()

# Xcode consumes this self-contained static product; CMake owns its source and link closure.
set(_bridge_framework "${CMAKE_CURRENT_BINARY_DIR}/KernariumNativeBridge.framework")
set(_bridge_bundle "${CMAKE_CURRENT_BINARY_DIR}/KernariumNativeBridgeResources.bundle")
configure_file(Framework.plist.in "${CMAKE_CURRENT_BINARY_DIR}/Framework.plist" @ONLY)
add_custom_command(OUTPUT "${_bridge_framework}/KernariumNativeBridge"
    COMMAND "${CMAKE_COMMAND}" -E make_directory "${_bridge_framework}/Headers" "${_bridge_framework}/Modules"
    COMMAND xcrun libtool -static -o "${_bridge_framework}/KernariumNativeBridge"
        "$<TARGET_FILE:KernariumNativeScriptHost>" ${_bridge_archives}
    COMMAND xcrun strip -S "${_bridge_framework}/KernariumNativeBridge"
    COMMAND "${CMAKE_COMMAND}" -E copy_if_different
        "${CMAKE_CURRENT_SOURCE_DIR}/NativeScriptHost.h" "${CMAKE_CURRENT_SOURCE_DIR}/BridgeConnection.h"
        "${CMAKE_CURRENT_SOURCE_DIR}/KernariumNativeBridge.h" "${_bridge_framework}/Headers"
    COMMAND "${CMAKE_COMMAND}" -E copy_if_different
        "${CMAKE_CURRENT_SOURCE_DIR}/module.modulemap" "${_bridge_framework}/Modules/module.modulemap"
    COMMAND "${CMAKE_COMMAND}" -E copy_if_different
        "${CMAKE_CURRENT_BINARY_DIR}/Framework.plist" "${_bridge_framework}/Info.plist"
    DEPENDS KernariumNativeScriptHost ${_bridge_archives} NativeScriptHost.h BridgeConnection.h
        KernariumNativeBridge.h module.modulemap "${CMAKE_CURRENT_BINARY_DIR}/Framework.plist"
    VERBATIM)
set(_bridge_resources
    "${_bridge_bundle}/${UML_APPLE_PLATFORM}/metadata-arm64.bin"
    "${_bridge_bundle}/${UML_APPLE_PLATFORM}/objects.js"
    "${_bridge_bundle}/${UML_APPLE_PLATFORM}/native-host.js"
    "${_bridge_bundle}/Info.plist")
add_custom_command(OUTPUT ${_bridge_resources}
    COMMAND "${CMAKE_COMMAND}" -E make_directory "${_bridge_bundle}/${UML_APPLE_PLATFORM}"
    COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${_metadata_binary}"
        "${PROJECT_SOURCE_DIR}/tools/ios-bridge/runtime/objects.js"
        "${PROJECT_SOURCE_DIR}/tools/ios-bridge/runtime/native-host.js"
        "${_bridge_bundle}/${UML_APPLE_PLATFORM}"
    COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${CMAKE_CURRENT_SOURCE_DIR}/Resources.plist"
        "${_bridge_bundle}/Info.plist"
    DEPENDS ios-bridge-sdk-metadata "${_metadata_binary}" Resources.plist
        "${PROJECT_SOURCE_DIR}/tools/ios-bridge/runtime/objects.js"
        "${PROJECT_SOURCE_DIR}/tools/ios-bridge/runtime/native-host.js"
    VERBATIM)
add_custom_target(ios-bridge-framework DEPENDS
    "${_bridge_framework}/KernariumNativeBridge" ${_bridge_resources})
add_library(KernariumNativeBridge INTERFACE)
uml_declare_architecture_target(KernariumNativeBridge app)
add_dependencies(KernariumNativeBridge ios-bridge-framework)
target_include_directories(KernariumNativeBridge INTERFACE "${_bridge_framework}/Headers")
target_link_options(KernariumNativeBridge INTERFACE -ObjC)
target_link_libraries(KernariumNativeBridge INTERFACE
    "${_bridge_framework}/KernariumNativeBridge" ${_bridge_system_frameworks})
set(UML_IOS_BRIDGE_RESOURCE_DIRECTORY "${_bridge_bundle}/${UML_APPLE_PLATFORM}" PARENT_SCOPE)
