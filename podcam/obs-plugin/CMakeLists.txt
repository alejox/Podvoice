# Compilacion local (Linux, con libobs-dev) y pruebas. En CI, Mac y Windows se compilan
# con la plantilla oficial de plugins de OBS (ver ci/).
cmake_minimum_required(VERSION 3.22)
project(podcam-obs VERSION 0.1.0 LANGUAGES C CXX)
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

find_package(PkgConfig REQUIRED)
pkg_check_modules(FFMPEG REQUIRED IMPORTED_TARGET libavcodec libavutil)
find_package(Threads REQUIRED)

add_library(podcam-core STATIC src/ts_demux.cpp src/decoder.cpp src/link.cpp src/connect.cpp src/registry.cpp)
target_include_directories(podcam-core PUBLIC src ../windows/native/src) # adjust.h se comparte con Windows
target_link_libraries(podcam-core PUBLIC PkgConfig::FFMPEG Threads::Threads)
target_compile_options(podcam-core PRIVATE -Wall -Wextra -Wconversion -Wshadow)

add_executable(podcam-core-test tests/core_test.cpp)
target_link_libraries(podcam-core-test PRIVATE podcam-core)
enable_testing()
add_test(NAME core COMMAND podcam-core-test ${CMAKE_CURRENT_SOURCE_DIR}/../apple/PodcamKit/Tests/PodcamKitTests/Resources/android-sample.ts)

option(BUILD_PLUGIN "Compilar el plugin (necesita libobs, obs-frontend-api y Qt6)" ON)
if(BUILD_PLUGIN)
  find_package(libobs REQUIRED)
  find_package(obs-frontend-api REQUIRED)
  find_package(Qt6 REQUIRED COMPONENTS Core Widgets)
  set(CMAKE_AUTOMOC ON)
  add_library(podcam-obs MODULE src/plugin-main.cpp src/dock.cpp src/dock.h src/updater.cpp src/updater.h)
  target_compile_definitions(podcam-obs PRIVATE PODCAM_PLUGIN_VERSION="${PROJECT_VERSION}")
  target_link_libraries(podcam-obs PRIVATE podcam-core OBS::libobs OBS::obs-frontend-api Qt6::Core Qt6::Widgets)
  target_compile_options(podcam-obs PRIVATE -Wall -Wextra)
  set_target_properties(podcam-obs PROPERTIES PREFIX "")
endif()
