# SPDX-License-Identifier: GPL-2.0-or-later

if(NOT UML_APPLE_PLATFORM STREQUAL "ios-simulator" OR NOT TARGET KernariumNativeScriptHost)
    message(FATAL_ERROR "The bridge probe requires the NativeScript Simulator host")
endif()
set(_bridge_runtime "${PROJECT_SOURCE_DIR}/tools/ios-bridge/runtime")
set(_bridge_resources "${_bridge_runtime}/objects.js" "${_bridge_runtime}/native-host.js"
    "${CMAKE_CURRENT_SOURCE_DIR}/calendar-fixture.json"
    "${UML_IOS_BRIDGE_METADATA_BINARY}")
set_source_files_properties("${UML_IOS_BRIDGE_METADATA_BINARY}" PROPERTIES GENERATED TRUE)
set_source_files_properties(${_bridge_resources} PROPERTIES
    MACOSX_PACKAGE_LOCATION "Resources/bridge")
add_executable(KernariumBridgeProbe MACOSX_BUNDLE Probe.mm CalendarFixture.mm ${_bridge_resources})
uml_declare_architecture_target(KernariumBridgeProbe app)
target_link_libraries(KernariumBridgeProbe PRIVATE KernariumNativeScriptHost)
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
