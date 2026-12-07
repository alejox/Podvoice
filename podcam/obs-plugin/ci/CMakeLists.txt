# CMakeLists para compilar el plugin dentro de la plantilla oficial obs-plugintemplate (Mac y Windows en CI).
# CI copia este archivo y la carpeta src/ sobre una copia de la plantilla.
cmake_minimum_required(VERSION 3.28...3.30)

include("${CMAKE_CURRENT_SOURCE_DIR}/cmake/common/bootstrap.cmake" NO_POLICY_SCOPE)

project(${_name} VERSION ${_version})

include(compilerconfig)
include(defaults)
include(helpers)

add_library(${CMAKE_PROJECT_NAME} MODULE)

find_package(libobs REQUIRED)
find_package(obs-frontend-api REQUIRED)
find_package(Qt6 REQUIRED COMPONENTS Widgets Core)

# FFmpeg: el mismo que trae OBS (viene en las dependencias precompiladas de la plantilla).
find_path(PODCAM_FFMPEG_INCLUDE libavcodec/avcodec.h REQUIRED)
find_library(PODCAM_AVCODEC avcodec REQUIRED)
find_library(PODCAM_AVUTIL avutil REQUIRED)
message(STATUS "FFmpeg: ${PODCAM_FFMPEG_INCLUDE} ${PODCAM_AVCODEC} ${PODCAM_AVUTIL}")

target_include_directories(${CMAKE_PROJECT_NAME} PRIVATE "${PODCAM_FFMPEG_INCLUDE}")
target_link_libraries(
  ${CMAKE_PROJECT_NAME}
  PRIVATE OBS::libobs OBS::obs-frontend-api Qt6::Core Qt6::Widgets "${PODCAM_AVCODEC}" "${PODCAM_AVUTIL}"
)
if(WIN32)
  target_link_libraries(${CMAKE_PROJECT_NAME} PRIVATE ws2_32)
  target_compile_definitions(${CMAKE_PROJECT_NAME} PRIVATE NOMINMAX WIN32_LEAN_AND_MEAN _CRT_SECURE_NO_WARNINGS)
endif()
target_compile_definitions(${CMAKE_PROJECT_NAME} PRIVATE PODCAM_PLUGIN_VERSION="${_version}")
target_compile_options(
  ${CMAKE_PROJECT_NAME}
  PRIVATE $<$<CXX_COMPILER_ID:Clang,AppleClang>:-Wno-quoted-include-in-framework-header -Wno-comma -Wno-error>
)
set_target_properties(
  ${CMAKE_PROJECT_NAME}
  PROPERTIES AUTOMOC ON CXX_STANDARD 17 CXX_STANDARD_REQUIRED ON COMPILE_WARNING_AS_ERROR OFF
)

target_sources(
  ${CMAKE_PROJECT_NAME}
  PRIVATE
    src/plugin-main.cpp
    src/dock.cpp
    src/dock.h
    src/updater.cpp
    src/updater.h
    src/adjust.h
    src/ts_demux.cpp
    src/ts_demux.h
    src/decoder.cpp
    src/decoder.h
    src/link.cpp
    src/connect.cpp
    src/connect.h
    src/link.h
    src/registry.cpp
    src/registry.h
)

set_target_properties_plugin(${CMAKE_PROJECT_NAME} PROPERTIES OUTPUT_NAME ${_name})
