cmake_minimum_required(VERSION 3.16)
project(flashcom_core C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

option(FLASHCOM_BUILD_TESTS "Build tests and tools" ON)
option(FLASHCOM_SHARED "Build libflashcom as a shared library" OFF)

set(FLASHCOM_SOURCES
  ${CMAKE_CURRENT_LIST_DIR}/src/rs.cpp
  ${CMAKE_CURRENT_LIST_DIR}/src/tx.cpp
  ${CMAKE_CURRENT_LIST_DIR}/src/rx.cpp
  ${CMAKE_CURRENT_LIST_DIR}/third_party/monocypher.c)

if(FLASHCOM_SHARED)
  add_library(flashcom SHARED ${FLASHCOM_SOURCES})
else()
  add_library(flashcom STATIC ${FLASHCOM_SOURCES})
endif()
target_include_directories(flashcom PUBLIC ${CMAKE_CURRENT_LIST_DIR}/include)
if(NOT MSVC)
  target_compile_options(flashcom PRIVATE -O2 -Wall -Wextra -Wno-unused-parameter)
endif()

if(FLASHCOM_BUILD_TESTS AND CMAKE_SOURCE_DIR STREQUAL CMAKE_CURRENT_SOURCE_DIR)
  enable_testing()
  add_executable(flashcom_tests tests/test_core.cpp)
  target_link_libraries(flashcom_tests flashcom)
  add_test(NAME flashcom_tests COMMAND flashcom_tests)

  add_executable(flashsim tools/flashsim.cpp)
  target_link_libraries(flashsim flashcom)
  add_test(NAME flashsim_gate COMMAND flashsim --trials 10 --fps 30,60 --rates 5,8,10,15 --drops 0,0.02 --min-success 0.8)
  # realistic phone torch: slow turn-on, fast turn-off, jitter; arbitrary rates
  add_test(NAME flashsim_slow_torch COMMAND flashsim --trials 10 --fps 30 --rates 5,7,8,9,10 --drops 0,0.02 --jitter 10 --onlat 45 --offlat 8 --min-success 0.9)
endif()
