cmake_minimum_required(VERSION 3.16)
project(hdcctl_quickjs_probe C)
if(NOT DEFINED QUICKJS_SOURCE OR NOT EXISTS "${QUICKJS_SOURCE}/quickjs.c")
  message(FATAL_ERROR "Set QUICKJS_SOURCE to the extracted QuickJS source directory")
endif()
add_executable(quickjs_probe ../quickjs-probe.c
  "${QUICKJS_SOURCE}/quickjs.c" "${QUICKJS_SOURCE}/dtoa.c"
  "${QUICKJS_SOURCE}/libregexp.c" "${QUICKJS_SOURCE}/libunicode.c"
  "${QUICKJS_SOURCE}/cutils.c")
target_include_directories(quickjs_probe PRIVATE "${QUICKJS_SOURCE}")
target_compile_definitions(quickjs_probe PRIVATE _GNU_SOURCE CONFIG_VERSION="2026-06-04")
target_link_libraries(quickjs_probe PRIVATE m)
if(NOT OHOS)
  target_link_libraries(quickjs_probe PRIVATE pthread dl)
endif()
