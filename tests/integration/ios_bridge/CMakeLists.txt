# SPDX-License-Identifier: GPL-2.0-or-later

if(NOT UML_APPLE_PLATFORM STREQUAL "ios-simulator" OR NOT TARGET KernariumNativeScriptHost)
    message(FATAL_ERROR "The bridge probe requires the NativeScript Simulator host")
endif()
set(_bridge_runtime "${UML_IOS_BRIDGE_RESOURCE_DIRECTORY}")
set(_bridge_resources "${_bridge_runtime}/objects.js" "${_bridge_runtime}/native-host.js"
    "${CMAKE_CURRENT_SOURCE_DIR}/calendar-fixture.json"
    "${_bridge_runtime}/metadata-arm64.bin")
set_source_files_properties("${_bridge_runtime}/objects.js" "${_bridge_runtime}/native-host.js"
    "${_bridge_runtime}/metadata-arm64.bin" PROPERTIES GENERATED TRUE)
set_source_files_properties(${_bridge_resources} PROPERTIES
    MACOSX_PACKAGE_LOCATION "Resources/bridge")
add_executable(KernariumBridgeProbe MACOSX_BUNDLE Probe.mm CalendarFixture.mm ${_bridge_resources})
uml_declare_architecture_target(KernariumBridgeProbe app)
target_link_libraries(KernariumBridgeProbe PRIVATE KernariumNativeBridge)
set_target_properties(KernariumBridgeProbe PROPERTIES
    MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_SOURCE_DIR}/Probe.plist.in"
    MACOSX_BUNDLE_GUI_IDENTIFIER "org.example.kernarium.bridge-probe"
    MACOSX_BUNDLE_BUNDLE_VERSION "1"
    MACOSX_BUNDLE_SHORT_VERSION_STRING "1.0")
uml_add_integration_test(NAME ios-bridge-native
    COMMAND "${Python3_EXECUTABLE}" "${CMAKE_CURRENT_SOURCE_DIR}/run_native.py"
        --app-executable "$<TARGET_FILE:KernariumBridgeProbe>"
    LABELS "kernarium;bridge;apple-package"
    TIMEOUT 660)
set(UML_IOS_BRIDGE_TEST_PEER_IMAGE "" CACHE STRING "Prepared Debian arm64 image for guest SDK interoperability")
if(UML_IOS_BRIDGE_TEST_PEER_IMAGE)
    uml_add_integration_test(NAME ios-bridge-rpc
        COMMAND "${Python3_EXECUTABLE}" "${CMAKE_CURRENT_SOURCE_DIR}/run_native.py"
            --app-executable "$<TARGET_FILE:KernariumBridgeProbe>"
            --rpc-image "${UML_IOS_BRIDGE_TEST_PEER_IMAGE}"
        LABELS "kernarium;bridge;apple-package"
        TIMEOUT 840)
endif()
