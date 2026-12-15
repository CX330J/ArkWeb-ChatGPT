cmake_minimum_required(VERSION 3.5.0)
project(arkweb_device_tests)

# Hvigor skips the native build for a HAP without a cpp test source set.
# Share the app bridge and ABI filters. The optional ARM64 core is never
# substituted with a mock on x86_64.
add_subdirectory(../../main/cpp app_bridge)
