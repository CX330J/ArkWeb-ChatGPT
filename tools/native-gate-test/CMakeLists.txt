cmake_minimum_required(VERSION 3.16)
project(muse_web_egress_gate_test LANGUAGES CXX)
set(CMAKE_CXX_STANDARD 17)
add_executable(web_egress_gate_test
    ../test-web-egress-native.cpp
    ../../entry/src/main/cpp/web_egress_gate.cpp)
target_include_directories(web_egress_gate_test PRIVATE ../../entry/src/main/cpp)
