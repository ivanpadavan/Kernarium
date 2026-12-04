# SPDX-License-Identifier: GPL-2.0-or-later

find_program(UML_NODE_EXECUTABLE NAMES node)
if(UML_NODE_EXECUTABLE)
    uml_add_tooling_test(
        NAME ios-bridge-objects
        COMMAND ${UML_NODE_EXECUTABLE} --test
            ${CMAKE_CURRENT_LIST_DIR}/test_objects.cjs
        LABELS "kernarium;bridge"
        TIMEOUT 30)
endif()
