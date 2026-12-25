cmake_minimum_required(VERSION 3.16)
project(muse_web_egress_gate_test LANGUAGES CXX)
set(CMAKE_CXX_STANDARD 17)
option(MUSE_WEB_EGRESS_TEST_FAULTS "Exercise DNS, syscall and network-binding failures" ON)
enable_testing()
find_package(Threads REQUIRED)

add_executable(web_egress_gate_test
    ../test-web-egress-native.cpp
    ../../entry/src/main/cpp/web_egress_gate.cpp)
target_include_directories(web_egress_gate_test PRIVATE ../../entry/src/main/cpp)
target_link_libraries(web_egress_gate_test PRIVATE Threads::Threads)
target_link_options(web_egress_gate_test PRIVATE -Wl,--wrap=getaddrinfo)
add_test(NAME native_gate COMMAND web_egress_gate_test)

add_executable(web_egress_gate_production_policy_test
    ../test-web-egress-native.cpp
    ../../entry/src/main/cpp/web_egress_gate.cpp)
target_include_directories(web_egress_gate_production_policy_test PRIVATE ../../entry/src/main/cpp)
target_compile_definitions(web_egress_gate_production_policy_test PRIVATE
    MUSE_OHOS_NETWORK_BINDING MUSE_WEB_EGRESS_TEST_OHOS_STUBS MUSE_WEB_EGRESS_TEST_PRODUCTION_POLICY)
target_link_libraries(web_egress_gate_production_policy_test PRIVATE Threads::Threads)
add_test(NAME native_gate_policy COMMAND web_egress_gate_production_policy_test)

if(MUSE_WEB_EGRESS_TEST_FAULTS)
    target_compile_definitions(web_egress_gate_test PRIVATE MUSE_WEB_EGRESS_TEST_DNS MUSE_WEB_EGRESS_TEST_FAULTS)
    target_link_options(web_egress_gate_test PRIVATE
        -Wl,--wrap=freeaddrinfo,--wrap=socket,--wrap=pthread_create,--wrap=poll,--wrap=accept,--wrap=connect)
    target_compile_definitions(web_egress_gate_production_policy_test PRIVATE MUSE_WEB_EGRESS_TEST_FAULTS)
    target_link_options(web_egress_gate_production_policy_test PRIVATE -Wl,--wrap=connect)
endif()

set_tests_properties(native_gate native_gate_policy PROPERTIES TIMEOUT 180)
