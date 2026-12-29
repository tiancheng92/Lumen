#
#  Mirage Wallpaper
#
#  Copyright © 2026 王孝慈. All rights reserved.
#

add_executable(SceneBaker SceneBakerLauncher.cpp)
target_link_libraries(SceneBaker PRIVATE LumenSceneEngine)
target_compile_features(SceneBaker PRIVATE cxx_std_20)
