cmake_minimum_required(VERSION 3.18)
project(flashcom_android C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CORE ${CMAKE_CURRENT_LIST_DIR}/../../../../../../core)

# One shared library: the portable core (used by Dart via FFI) + the JNI bridge
# (used by the Kotlin camera thread). Both talk to the same fc_rx instances.
add_library(flashcom SHARED
  ${CORE}/src/rs.cpp
  ${CORE}/src/tx.cpp
  ${CORE}/src/rx.cpp
  ${CORE}/third_party/monocypher.c
  jni_bridge.cpp)
target_include_directories(flashcom PRIVATE ${CORE}/include)
target_compile_options(flashcom PRIVATE -O3 -fvisibility=hidden)
target_link_options(flashcom PRIVATE "-Wl,-z,max-page-size=16384")
target_link_libraries(flashcom log)
