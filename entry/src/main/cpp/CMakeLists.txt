cmake_minimum_required(VERSION 3.13)
project(arkweb_chatgpt)

set(NATIVERENDER_ROOT_PATH ${CMAKE_CURRENT_SOURCE_DIR})

include_directories(${NATIVERENDER_ROOT_PATH}
                    ${NATIVERENDER_ROOT_PATH}/include)

# ArkTS imports this bridge as libmihomo.so.
add_library(mihomo SHARED napi_init.cpp web_egress_gate.cpp)
target_compile_definitions(mihomo PRIVATE MUSE_OHOS_NETWORK_BINDING=1)
target_compile_options(mihomo PRIVATE -fvisibility=hidden -fvisibility-inlines-hidden)
target_link_options(mihomo PRIVATE -Wl,--gc-sections -Wl,--exclude-libs,ALL)

# Link against the OHOS runtime libraries.
target_link_libraries(mihomo PUBLIC
    libace_napi.z.so
    libhilog_ndk.z.so
    libnet_connection.so
)

# ---------------------------------------------------------------------------
# About libmihomo_core.so (Go c-shared kernel)
#
# Deliberately NOT declared here as an IMPORTED library to link against.
# Our NAPI layer uses runtime dlopen("libmihomo_core.so") + dlsym instead of
# compile-time binding. Two practical benefits:
#   1) If the kernel is missing or fails to load, the app still starts normally
#      and only proxy calls report errors - instead of the whole package failing
#      at dynamic-link time;
#   2) Swapping kernel versions only requires replacing
#      libs/<abi>/libmihomo_core.so, no C++ rebuild needed.
#
# libmihomo_core.so is packaged into the HAP by hvigor from
# entry/libs/<abi>/ automatically, and lands under
# <bundleCodeDir>/libs/<abi>/ at runtime (see napi_init.cpp). Only arm64-v8a
# ships the kernel today; on x86_64 the dlopen fails gracefully and reports
# { ok: false, error } instead of crashing the app.
# ---------------------------------------------------------------------------
