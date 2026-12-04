# SPDX-License-Identifier: GPL-2.0-or-later

if(NOT UML_APPLE_PLATFORM MATCHES "^ios")
    message(FATAL_ERROR "The NativeScript host requires an iOS SDK")
endif()
set(UML_IOS_BRIDGE_DEPENDENCY_PREFIX
    "${PROJECT_SOURCE_DIR}/.build/dependencies/ios-bridge/${UML_APPLE_PLATFORM}-arm64"
    CACHE PATH "Verified static NativeScript and Cap'n Proto prefix")
set(_bridge_builder "${PROJECT_SOURCE_DIR}/dependencies/build-ios-bridge.py")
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
    "${_bridge_builder}" "${PROJECT_SOURCE_DIR}/dependencies/manifest.tsv"
    "${PROJECT_SOURCE_DIR}/dependencies/ios-bridge/archives.tsv"
    "${UML_IOS_BRIDGE_TOOLS_PREFIX}/share/ios-bridge/receipt.json"
    "${UML_IOS_BRIDGE_DEPENDENCY_PREFIX}/share/ios-bridge/receipt.json")
add_custom_target(ios-bridge-dependencies-verify
    COMMAND "${Python3_EXECUTABLE}" "${_bridge_builder}"
        --platform "${UML_APPLE_PLATFORM}" --prefix "${UML_IOS_BRIDGE_DEPENDENCY_PREFIX}" --verify-only
    COMMAND "${Python3_EXECUTABLE}" "${_bridge_builder}"
        --platform macos --prefix "${UML_IOS_BRIDGE_TOOLS_PREFIX}" --verify-only
    VERBATIM)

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
target_include_directories(KernariumNativeScriptHost PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}")
target_include_directories(KernariumNativeScriptHost SYSTEM PRIVATE
    "${UML_IOS_BRIDGE_DEPENDENCY_PREFIX}/include")
target_include_directories(KernariumNativeScriptHost PRIVATE "${CMAKE_CURRENT_BINARY_DIR}")
target_link_options(KernariumNativeScriptHost INTERFACE -ObjC)
target_link_libraries(KernariumNativeScriptHost PUBLIC
    "-framework Foundation" "-framework UIKit" "-framework CoreFoundation"
    "-framework QuartzCore" "-framework MobileCoreServices" "-framework EventKit")
foreach(_library NativeScript ffi zip v8_libbase v8_libplatform v8_base_without_compiler
        v8_compiler v8_bigint v8_snapshot v8_third_party cppgc_base
        torque_generated_initializers torque_generated_definitions v8_heap_base
        crdtp crdtp_platform inspector inspector_string_conversions)
    set(_archive "${UML_IOS_BRIDGE_DEPENDENCY_PREFIX}/lib/lib${_library}.a")
    if(NOT EXISTS "${_archive}")
        message(FATAL_ERROR "Bridge dependency prefix is missing ${_library}")
    endif()
    target_link_libraries(KernariumNativeScriptHost PUBLIC "${_archive}")
endforeach()
foreach(_library capnp-rpc capnp kj-async kj)
    target_link_libraries(KernariumNativeScriptHost PUBLIC
        "${UML_IOS_BRIDGE_DEPENDENCY_PREFIX}/lib/lib${_library}.a")
endforeach()
