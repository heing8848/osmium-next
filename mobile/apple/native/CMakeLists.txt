cmake_minimum_required(VERSION 3.22)
project(osmium_apple_engine LANGUAGES C CXX OBJCXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_OBJCXX_STANDARD 20)
set(CMAKE_OBJCXX_STANDARD_REQUIRED ON)

get_filename_component(OSMIUM_MOBILE_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../.." ABSOLUTE)
get_filename_component(OSMIUM_REPO_ROOT "${OSMIUM_MOBILE_ROOT}/.." ABSOLUTE)

set(OSMIUM_SHARED_CPP "${OSMIUM_MOBILE_ROOT}/android/app/src/main/cpp")
set(OSMIUM_PROTOCOL_INCLUDE "${OSMIUM_REPO_ROOT}/native/osmium-engine/include")
set(OSMIUM_OPUS_DIR "${OSMIUM_REPO_ROOT}/native/deps/opus")
set(OSMIUM_MBEDTLS_DIR "${OSMIUM_MOBILE_ROOT}/third_party/mbedtls")

# Build libopus statically from repo dependency
set(OPUS_BUILD_TESTING OFF CACHE BOOL "" FORCE)
set(OPUS_BUILD_PROGRAMS OFF CACHE BOOL "" FORCE)
set(OPUS_BUILD_SHARED_LIBRARY OFF CACHE BOOL "" FORCE)
set(OPUS_INSTALL_PKG_CONFIG_MODULE OFF CACHE BOOL "" FORCE)
set(OPUS_INSTALL_CMAKE_CONFIG_MODULE OFF CACHE BOOL "" FORCE)
add_subdirectory("${OSMIUM_OPUS_DIR}" "${CMAKE_CURRENT_BINARY_DIR}/opus" EXCLUDE_FROM_ALL)

# Build mbedTLS (mbedcrypto) statically
set(ENABLE_TESTING OFF CACHE BOOL "" FORCE)
set(ENABLE_PROGRAMS OFF CACHE BOOL "" FORCE)
set(USE_SHARED_MBEDTLS_LIBRARY OFF CACHE BOOL "" FORCE)
set(USE_STATIC_MBEDTLS_LIBRARY ON CACHE BOOL "" FORCE)
set(MBEDTLS_FATAL_WARNINGS OFF CACHE BOOL "" FORCE)
add_subdirectory("${OSMIUM_MBEDTLS_DIR}" "${CMAKE_CURRENT_BINARY_DIR}/mbedtls" EXCLUDE_FROM_ALL)

add_library(osmium_mobile_engine STATIC
    "${OSMIUM_SHARED_CPP}/MobileCrypto.cpp"
    "${OSMIUM_SHARED_CPP}/MobileTransport.cpp"
    "${OSMIUM_SHARED_CPP}/VideoReassembler.cpp"
    "${OSMIUM_SHARED_CPP}/OsmiumMobileApi.cpp"
    "${CMAKE_CURRENT_SOURCE_DIR}/AppleSurfaceRegistry.mm"
    "${CMAKE_CURRENT_SOURCE_DIR}/AppleVideoDecoder.mm"
    "${CMAKE_CURRENT_SOURCE_DIR}/AppleAudioEngine.mm"
)

target_include_directories(osmium_mobile_engine PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}"
    "${OSMIUM_SHARED_CPP}"
    "${OSMIUM_PROTOCOL_INCLUDE}"
    "${OSMIUM_OPUS_DIR}/include"
    "${OSMIUM_MBEDTLS_DIR}/include"
)

target_compile_definitions(osmium_mobile_engine PRIVATE
    OSMIUM_MOBILE_APPLE=1
)

target_compile_options(osmium_mobile_engine PRIVATE
    -fobjc-arc
    -fvisibility=default
)

target_link_libraries(osmium_mobile_engine PUBLIC
    opus
    mbedcrypto
)

# Merge osmium_mobile_engine + libopus + libmbedcrypto into a single self-contained
# static library so Xcode / CocoaPods links everything with one -force_load flag.
set(OSMIUM_BUNDLE_ARCHIVE "${CMAKE_CURRENT_BINARY_DIR}/libosmium_mobile_engine_all.a")
add_custom_target(osmium_mobile_engine_bundle ALL
    COMMAND /usr/bin/libtool -static -o "${OSMIUM_BUNDLE_ARCHIVE}"
        "$<TARGET_FILE:osmium_mobile_engine>"
        "$<TARGET_FILE:opus>"
        "$<TARGET_FILE:mbedcrypto>"
    DEPENDS osmium_mobile_engine opus mbedcrypto
    COMMENT "Merging Osmium Apple Engine + Opus + mbedTLS into libosmium_mobile_engine_all.a"
)

# Optional native ABI + crypto self-test executable on macOS host CI runners
if(NOT CMAKE_SYSTEM_NAME STREQUAL "iOS")
    add_executable(osmium_apple_abi_test
        "${CMAKE_CURRENT_SOURCE_DIR}/AppleAbiSmokeTest.cpp"
    )
    target_include_directories(osmium_apple_abi_test PRIVATE
        "${CMAKE_CURRENT_SOURCE_DIR}"
        "${OSMIUM_SHARED_CPP}"
    )
    target_link_libraries(osmium_apple_abi_test PRIVATE
        osmium_mobile_engine
        "-framework VideoToolbox"
        "-framework CoreMedia"
        "-framework CoreVideo"
        "-framework AudioToolbox"
        "-framework CoreFoundation"
    )
endif()
