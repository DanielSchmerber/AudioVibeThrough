# The Flutter tooling requires that developers have CMake 3.10 or later
# installed. You should not increase this version, as doing so will cause
# the plugin to fail to compile for some customers of the plugin.
cmake_minimum_required(VERSION 3.10)

project(ave_engine_library VERSION 0.1.0 LANGUAGES C)

add_library(ave_engine SHARED
  "ave_engine.c"
)

set_target_properties(ave_engine PROPERTIES
  PUBLIC_HEADER ave_engine.h
  OUTPUT_NAME "ave_engine"
)

target_compile_definitions(ave_engine PUBLIC DART_SHARED_LIB)

if (WIN32)
  target_link_libraries(ave_engine PRIVATE ws2_32 winmm ole32)
  if (MSVC)
    # Audio code should be optimised even in debug builds.
    target_compile_options(ave_engine PRIVATE /O2 /wd4244 /wd4267)
    string(REPLACE "/RTC1" "" CMAKE_C_FLAGS_DEBUG "${CMAKE_C_FLAGS_DEBUG}")
  endif()
endif()

if (ANDROID)
  target_compile_options(ave_engine PRIVATE -O2)
  target_link_libraries(ave_engine PRIVATE log m dl)
  # Support Android 15 16k page size
  target_link_options(ave_engine PRIVATE "-Wl,-z,max-page-size=16384")
endif()
