cmake_minimum_required(VERSION 3.24)
project(BayonettaMac LANGUAGES C CXX OBJC OBJCXX)

set(CMAKE_C_STANDARD 11)
set(CMAKE_CXX_STANDARD 20)

# Find Homebrew SDL3
find_path(SDL3_INCLUDE_DIR SDL3/SDL.h PATHS /opt/homebrew/include /usr/local/include REQUIRED)
find_library(SDL3_LIBRARY SDL3 PATHS /opt/homebrew/lib /usr/local/lib REQUIRED)

# Collect all 154 XRC-generated Bayonetta page C files
file(GLOB BAYO_PAGE_SOURCES "${CMAKE_SOURCE_DIR}/recomp/gen/src/page_*.c")
list(SORT BAYO_PAGE_SOURCES)

# Build lifted pages as a static library with exact XRC flags (compiled in parallel across all M5 cores!)
add_library(bayo_recomp STATIC
    ${BAYO_PAGE_SOURCES}
    "${CMAKE_SOURCE_DIR}/recomp/gen/xrc_table.c"
    "${CMAKE_SOURCE_DIR}/recomp/gen/src/overrides/ovr_crt.c"
)
target_include_directories(bayo_recomp PRIVATE
    "${CMAKE_SOURCE_DIR}/runtime/include"
    "${CMAKE_SOURCE_DIR}/third_party/XRC/include"
)
target_compile_options(bayo_recomp PRIVATE
    -O2
    -fno-strict-aliasing
    -fwrapv
    -ffp-contract=off
    -DXRC_NO_FIXED_BASE
    -w
)

# Native Apple Silicon macOS Runtime + Metal D3D9Ex + CoreAudio WASAPI + SDL3 Input/Icons
add_executable(BayonettaMac
    runtime/src/main.mm
    runtime/src/xrc_core.c
    runtime/src/win32_kernel.c
    runtime/src/win32_crt.c
    runtime/src/win32_user.mm
    runtime/src/steam_shim.c
    runtime/src/audio_wasapi.mm
    runtime/src/input_sdl3.mm
    runtime/src/dualsense_sdl3.mm
    runtime/src/icons_override.mm
    runtime/src/d3dx9_math.c
    runtime/src/d3d9_metal.mm
    runtime/src/hrr_timing.cpp
    runtime/src/bayo_fixes.cpp
    runtime/src/overlay_ui.mm
)

target_include_directories(BayonettaMac PRIVATE
    "${CMAKE_SOURCE_DIR}/runtime/include"
    "${CMAKE_SOURCE_DIR}/third_party/XRC/include"
    "${CMAKE_SOURCE_DIR}/build"
    "${SDL3_INCLUDE_DIR}"
)

target_compile_options(BayonettaMac PRIVATE
    -O2
    -fno-strict-aliasing
    -DXRC_NO_FIXED_BASE
    $<$<COMPILE_LANGUAGE:OBJC,OBJCXX>:-fobjc-arc>
)

target_link_libraries(BayonettaMac PRIVATE
    bayo_recomp
    "${SDL3_LIBRARY}"
    "-framework Cocoa"
    "-framework Metal"
    "-framework QuartzCore"
    "-framework AudioToolbox"
    "-framework CoreGraphics"
    "-framework Foundation"
    m
    pthread
)

# Increase main thread stack size to 16 MB for deeply nested recompiled guest calls
target_link_options(BayonettaMac PRIVATE "-Wl,-stack_size,0x1000000")
