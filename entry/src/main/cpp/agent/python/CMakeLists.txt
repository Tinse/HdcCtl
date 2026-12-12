cmake_minimum_required(VERSION 3.16)
add_library(hdcagent_python STATIC python_engine.cpp)
target_include_directories(hdcagent_python PUBLIC ${CMAKE_CURRENT_SOURCE_DIR})
target_compile_features(hdcagent_python PUBLIC cxx_std_17)
set_target_properties(hdcagent_python PROPERTIES POSITION_INDEPENDENT_CODE ON)

option(HDCCTL_ENABLE_LEGACY_PYTHON "Build the legacy embedded Python runtime" OFF)
if(HDCCTL_ENABLE_LEGACY_PYTHON AND OHOS_ARCH STREQUAL "arm64-v8a")
  enable_language(C)
  target_compile_definitions(hdcagent_python PRIVATE HDCCTL_HAS_CPYTHON=1)
  target_include_directories(hdcagent_python PRIVATE vendor/python3.13 vendor/python3.13/internal vendor vendor/modules)
  target_sources(hdcagent_python PRIVATE locale_module.c
    vendor/modules/mathmodule.c vendor/modules/_json.c vendor/modules/_datetimemodule.c
    vendor/modules/binascii.c vendor/modules/zlibmodule.c vendor/modules/arraymodule.c
    vendor/modules/_struct.c vendor/modules/_randommodule.c vendor/modules/_bisectmodule.c
    vendor/modules/_heapqmodule.c vendor/modules/_pickle.c vendor/modules/_csv.c
    vendor/modules/cmathmodule.c vendor/modules/unicodedata.c vendor/modules/_asynciomodule.c)
  add_library(hdcagent_cpython STATIC IMPORTED)
  set_target_properties(hdcagent_cpython PROPERTIES IMPORTED_LOCATION "${CMAKE_CURRENT_SOURCE_DIR}/libs/arm64-v8a/libpython3.13.a")
  add_library(hdcagent_python_zlib STATIC IMPORTED)
  set_target_properties(hdcagent_python_zlib PROPERTIES IMPORTED_LOCATION "${CMAKE_CURRENT_SOURCE_DIR}/libs/arm64-v8a/libz.a")
  target_link_libraries(hdcagent_python PUBLIC hdcagent_cpython hdcagent_python_zlib dl m)
  target_compile_options(hdcagent_python PRIVATE -Wno-unused-parameter -fvisibility=hidden)
  # Embedded Node has its own dependencies. Keep CPython/zlib implementation
  # symbols private so this target cannot interpose on the engine's libraries.
  target_link_options(hdcagent_python INTERFACE "-Wl,--exclude-libs,libhdcagent_python.a:libpython3.13.a:libz.a")
else()
  # No matching x86_64 CPython distribution is present. Never load arm64 code
  # on the simulator or substitute a fake successful implementation.
  target_compile_definitions(hdcagent_python PRIVATE HDCCTL_HAS_CPYTHON=0)
endif()
