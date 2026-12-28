# Native tests. From packages/ave_engine/test:
#   cmake -B build && cmake --build build --config Release
#   build/Release/jitter_test.exe && build/Release/engine_cli.exe loop 5
cmake_minimum_required(VERSION 3.10)
project(ave_engine_tests LANGUAGES C)

add_executable(jitter_test jitter_test.c)

add_library(ave_engine_static STATIC ../src/ave_engine.c)
if (WIN32)
  target_link_libraries(ave_engine_static PUBLIC ws2_32 winmm ole32)
else()
  target_link_libraries(ave_engine_static PUBLIC pthread m dl)
endif()
add_executable(engine_cli engine_cli.c)
target_link_libraries(engine_cli ave_engine_static)
