cmake_minimum_required(VERSION 3.28)
project(LumenVulkan VERSION 1.4.2 LANGUAGES C CXX OBJC OBJCXX)
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_OBJCXX_STANDARD 17)
set(CMAKE_VISIBILITY_INLINES_HIDDEN ON)
set(CMAKE_CXX_VISIBILITY_PRESET hidden)
set(CMAKE_OBJCXX_VISIBILITY_PRESET hidden)

foreach(option CLI ENABLE_TESTS ENABLE_HLSL ENABLE_CPP ENABLE_C_API ENABLE_UTIL)
    set(SPIRV_CROSS_${option} OFF CACHE BOOL "")
endforeach()
set(SPIRV_CROSS_SKIP_INSTALL ON CACHE BOOL "")
set(SPIRV_CROSS_NAMESPACE_OVERRIDE MVK_spirv_cross CACHE STRING "")
add_subdirectory("${DEPS}/SPIRV-Cross" cross EXCLUDE_FROM_ALL)
file(GLOB_RECURSE sources CONFIGURE_DEPENDS Common/*.mm MoltenVK/*.cpp MoltenVK/*.mm
    MoltenVK/*.m MoltenVK/*.c MoltenVKShaderConverter/*.mm MoltenVKShaderConverter/*.cpp)
add_library(MoltenVK SHARED ${sources})
configure_file(mvkGitRevDerived.h.in mvkGitRevDerived.h)
file(MAKE_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}/include")
file(CREATE_LINK "${CMAKE_CURRENT_SOURCE_DIR}/MoltenVK/API" "${CMAKE_CURRENT_BINARY_DIR}/include/MoltenVK" SYMBOLIC)
target_include_directories(MoltenVK PRIVATE . Common MoltenVK/API MoltenVK/Commands
    MoltenVK/GPUObjects MoltenVK/Layers MoltenVK/OS MoltenVK/Utility MoltenVK/Vulkan
    "${CMAKE_CURRENT_BINARY_DIR}" "${CMAKE_CURRENT_BINARY_DIR}/include"
    "${DEPS}/Vulkan-Headers/include" "${DEPS}/cereal/include")
target_compile_definitions(MoltenVK PRIVATE MVK_FRAMEWORK_VERSION=${PROJECT_VERSION}
    MVK_EXCLUDE_SPIRV_TOOLS=1 MVK_CONFIG_LOG_LEVEL=1 MVK_USE_METAL_PRIVATE_API=0)
target_compile_options(MoltenVK PRIVATE -Wno-deprecated-declarations)
target_link_libraries(MoltenVK PRIVATE spirv-cross-msl spirv-cross-reflect
    "-framework Foundation" "-framework Metal" "-framework AppKit" "-framework IOKit"
    "-framework IOSurface" "-framework QuartzCore")
