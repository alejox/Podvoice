cmake_minimum_required(VERSION 3.20)
project(podcam_windows_native CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>")  # sin dependencia del VC++ redistributable
add_compile_definitions(UNICODE _UNICODE WIN32_LEAN_AND_MEAN NOMINMAX _WIN32_WINNT=0x0A00 NTDDI_VERSION=0x0A00000C)
add_compile_options(/W4 /permissive- /EHsc /utf-8)

# Decodificacion (Media Foundation) + cliente de la camara virtual. La usa la app C#.
add_library(podcam_native SHARED src/decoder.cpp src/vcam_client.cpp src/test_capture.cpp)
target_link_libraries(podcam_native PRIVATE mf mfplat mfuuid mfreadwrite wmcodecdspuuid ole32)

# Camara virtual: fuente de Media Foundation registrada como COM (regsvr32).
add_library(podcam_vcam SHARED vcam/dllmain.cpp vcam/source.cpp vcam/stream.cpp vcam/podcam_vcam.def)
target_link_libraries(podcam_vcam PRIVATE mfplat mfuuid ole32 advapi32 propsys)
